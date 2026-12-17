--[[
Ironvault - Actions.lua: the auction house gateway

This is the ONLY file of the addon that calls the auction house's acting and query functions
(C_AuctionHouse.PostItem, PostCommodity, PlaceBid, StartCommoditiesPurchase, ConfirmCommoditiesPurchase,
CancelCommoditiesPurchase, CancelAuction, SendSearchQuery, SendSellSearchQuery, SendBrowseQuery,
RequestMoreBrowseResults, ReplicateItems, QueryOwnedAuctions). A test checks that no other file does.

SAFETY (the rules are at the top of Core.lua):
  * One press, one action. Every function here that acts (Post, Cancel, BuyItem, StartCommodityBuy,
    ConfirmCommodityBuy, StartFullScan) is called only from a click on one of Ironvault's own buttons or
    rows, and does one thing. The game also refuses posting, buying and cancelling without a real click.
  * Reading: each Search/Browse call sends one query, started by the player's click. When the game's
    throttle is busy, or the client doesn't know the item yet, that one query waits for the game's event
    (AUCTION_HOUSE_THROTTLED_SYSTEM_READY, ITEM_KEY_ITEM_INFO_RECEIVED). Nothing is retried or repeated.
  * Event handlers only read what the game sent and pass it on (ns.AH.Subscribe). No OnUpdate, no timers.

  ns.AH.IsOpen() -> bool
  ns.AH.Subscribe(name, fn)   "show", "closed", "ready", "results", "browse", "commodityPrice",
                              "commodityFailed", "owned", "replicate", "posted", "error",
                              and also "cancelled" (auctionID) and "bought" (kind, itemID | auctionID)
  ns.AH.WhenReady(fn)
  ns.AH.SearchSell(itemLocation), ns.AH.SearchItem(itemKey), ns.AH.Browse(query), ns.AH.MoreBrowse()
  ns.AH.LoadOwned()           QueryOwnedAuctions: the game cancels only auctions it has listed for you
  ns.AH.Post, Deposit, IsCommodity, IsSellItemValid, Cancel, CancelCost, BuyItem, StartCommodityBuy, ConfirmCommodityBuy,
  CancelCommodityBuy, FullScanState, StartFullScan, ReplicateCount, ReplicateInfo, ReplicateLink
  (see docs/auction-ui-contracts.md section 5)

"results" callback: fn(itemKey, kind, rows, complete). kind = "commodity" | "item". Rows are sorted by
unit price (auctions without a buyout last), each:
  { auctionID=, ownedAuctionID= (yours only), owned=bool, unit= copper per unit, buyout= copper for the
    whole auction | nil, bid= copper | nil, bidOnly= true when there is no buyout, quantity=,
    timeLeft= Enum.AuctionHouseTimeLeftBand, timeLeftSeconds= (commodities), itemID=, link=, suffix= }
SearchSell searches the plain item (every level and suffix); callers filter by row.suffix.
]]

local addonName, ns = ...
ns.loaded["Actions.lua"] = true

local AH = {}
ns.AH = AH

local floor = math.floor
local FULL_SCAN_COOLDOWN = 15 * 60   -- the game allows one ReplicateItems every 15 minutes

---------------------------------------------------------------------------------------------------
-- Subscribers
---------------------------------------------------------------------------------------------------

local subscribers = {}   -- name -> { fn, ... }

function AH.Subscribe(name, fn)
  if type(name) ~= "string" or type(fn) ~= "function" then return end
  local list = subscribers[name]
  if not list then
    list = {}
    subscribers[name] = list
  end
  list[#list + 1] = fn
end

local function Fire(name, ...)
  local list = subscribers[name]
  if not list then return end
  for i = 1, #list do
    local ok, err = pcall(list[i], ...)
    if not ok then ns.LogError("AH:" .. name, err) end
  end
end

local function CAH(name)
  return C_AuctionHouse and C_AuctionHouse[name]
end

-- A getter's answer, or nil when the client lacks it or it fails.
local function Ask(name, ...)
  local f = CAH(name)
  if not f then return nil end
  local ok, v = pcall(f, ...)
  if ok then return v end
  return nil
end

-- A short log of this gateway's steps (search sent, waiting, results), so a problem seen in game can be
-- read from the saved file afterwards: IronvaultDB.ahlog, the newest LOG_MAX lines. Own bookkeeping only.
local LOG_MAX = 80
local function Trace(step, a, b, c)
  local db = ns.db
  if not db then return end
  if type(db.ahlog) ~= "table" then db.ahlog = {} end
  local log = db.ahlog
  log[#log + 1] = string.format("%s %s %s %s %s", tostring(ns.now()), step, tostring(a), tostring(b), tostring(c))
  while #log > LOG_MAX do table.remove(log, 1) end
end

---------------------------------------------------------------------------------------------------
-- State
---------------------------------------------------------------------------------------------------

local isOpen = false
local readyQueue = {}       -- functions waiting for the throttle (each sends one query)
local keyWaits = {}         -- itemID -> the one query waiting for that item's info
local wanted = {}           -- itemID -> true for items Ironvault searched this visit
local pending = {}          -- itemID -> { go = fn, sends = n }: a search still waiting for usable results
local MAX_SENDS = 3         -- one click's search is sent at most this often (see Incomplete below)
local browsing = false      -- Ironvault sent the current browse query
local pendingPost = nil     -- the last post, kept until the game confirms or refuses it
local commodityBuy = nil    -- { itemID=, quantity= } between Start and Confirm/Cancel
local scanning = false      -- a ReplicateItems is waiting for its results

local function UIStore()
  local db = ns.db
  if db then
    if type(db.ui) ~= "table" then db.ui = {} end
    return db.ui
  end
  AH._ui = AH._ui or {}
  return AH._ui
end

function AH.IsOpen()
  return isOpen
end

local function IsAuctioneer(kind)
  local E = Enum and Enum.PlayerInteractionType
  return E ~= nil and kind ~= nil and kind == E.Auctioneer
end

local BUILD = "2.0.1"   -- names the code that wrote each step-log line

local function Opened()
  if isOpen then return end
  isOpen = true
  Trace("open", BUILD)
  Fire("show")
end

local function Closed()
  if not isOpen then return end
  isOpen = false
  readyQueue = {}
  keyWaits = {}
  wanted = {}
  pending = {}
  browsing = false
  pendingPost = nil
  commodityBuy = nil
  if scanning then
    scanning = false
    Fire("error", "The full scan stopped because the auction house closed.")
  end
  Fire("closed")
end

ns.On("PLAYER_INTERACTION_MANAGER_FRAME_SHOW", function(_, kind)
  if IsAuctioneer(ns.plain(kind)) then Opened() end
end)
ns.On("PLAYER_INTERACTION_MANAGER_FRAME_HIDE", function(_, kind)
  if IsAuctioneer(ns.plain(kind)) then Closed() end
end)
ns.On("AUCTION_HOUSE_SHOW", function() Opened() end)
ns.On("AUCTION_HOUSE_CLOSED", function() Closed() end)

---------------------------------------------------------------------------------------------------
-- Throttle
---------------------------------------------------------------------------------------------------

local function ThrottleReady()
  local f = CAH("IsThrottledMessageSystemReady")
  if not f then return true end
  local ok, ready = pcall(f)
  if not ok then return true end
  return ready and true or false
end

-- Runs fn now when the game's AH throttle is ready, else when it says it is
-- (AUCTION_HOUSE_THROTTLED_SYSTEM_READY). Event-driven only.
function AH.WhenReady(fn)
  if type(fn) ~= "function" then return end
  if ThrottleReady() then
    ns.Safe("AH.WhenReady", fn)
  else
    readyQueue[#readyQueue + 1] = fn
    Trace("wait-throttle", #readyQueue)
  end
end

ns.On("AUCTION_HOUSE_THROTTLED_SYSTEM_READY", function()
  if readyQueue[1] then Trace("ready", #readyQueue) end
  Fire("ready")
  -- Each waiting function sends one query, which makes the throttle busy again.
  while readyQueue[1] and isOpen and ThrottleReady() do
    local fn = table.remove(readyQueue, 1)
    ns.Safe("AH.WhenReady", fn)
  end
end)

-- The game ignores a search for an item whose details the client hasn't loaded yet. Asking for the
-- details (GetItemKeyInfo) loads them, and ITEM_KEY_ITEM_INFO_RECEIVED says when they are there.
local function SendWhenKnown(itemKey, send)
  local getInfo = CAH("GetItemKeyInfo")
  local info = getInfo and getInfo(itemKey)
  if info or not getInfo then
    AH.WhenReady(send)
  else
    keyWaits[itemKey.itemID] = send   -- a newer search for the same item replaces the older one
    Trace("wait-info", itemKey.itemID)
  end
end

ns.On("ITEM_KEY_ITEM_INFO_RECEIVED", function(_, itemID)
  itemID = ns.num(itemID)
  local send = itemID and keyWaits[itemID]
  if not send then return end
  keyWaits[itemID] = nil
  Trace("info", itemID)
  if isOpen then AH.WhenReady(send) end
end)

---------------------------------------------------------------------------------------------------
-- Helpers
---------------------------------------------------------------------------------------------------

local function ValidLocation(loc)
  if type(loc) ~= "table" or not loc.IsValid then return false end
  local ok, valid = pcall(loc.IsValid, loc)
  if not ok or not valid then return false end
  if C_Item and C_Item.DoesItemExist then
    local ok2, exists = pcall(C_Item.DoesItemExist, loc)
    if ok2 and not exists then return false end
  end
  return true
end

local function SortOrder(name, fallback)
  local E = Enum and Enum.AuctionHouseSortOrder
  return (E and E[name]) or fallback
end

local function Sorts(commodity)
  if commodity then
    return { { sortOrder = SortOrder("Price", 0), reverseSort = false } }
  end
  return { { sortOrder = SortOrder("Buyout", 4), reverseSort = false } }
end

local function BrowseSorts()
  return {
    { sortOrder = SortOrder("Price", 0), reverseSort = false },
    { sortOrder = SortOrder("Name", 1), reverseSort = false },
  }
end

-- Seconds left -> the time-left band item results use (2/8/24h durations).
local function Band(seconds)
  if type(seconds) ~= "number" then return nil end
  local E = Enum and Enum.AuctionHouseTimeLeftBand
  if seconds < 30 * 60 then return E and E.Short or 0 end
  if seconds < 2 * 3600 then return E and E.Medium or 1 end
  if seconds < 8 * 3600 then return E and E.Long or 2 end
  return E and E.VeryLong or 3
end

local function ItemLink(itemID)
  local getInfo = (C_Item and C_Item.GetItemInfo) or GetItemInfo
  if not getInfo then return nil end
  local ok, _, link = pcall(getInfo, itemID)
  if ok then return ns.str(link) end
  return nil
end

local function SortRows(rows)
  table.sort(rows, function(a, b)
    if (a.bidOnly or false) ~= (b.bidOnly or false) then return not a.bidOnly end
    if a.unit ~= b.unit then return a.unit < b.unit end
    return a.order < b.order
  end)
end

local function IsCommodityKey(itemKey)
  local getInfo = CAH("GetItemKeyInfo")
  if not getInfo then return false end
  local ok, info = pcall(getInfo, itemKey)
  return ok and type(info) == "table" and info.isCommodity and true or false
end

---------------------------------------------------------------------------------------------------
-- Searches (one query per call; the player's click starts it)
---------------------------------------------------------------------------------------------------

-- Weapon or armour (class 2 or 4): these use the sell search, everything else a plain search.
local function IsEquipment(itemID)
  local getInfo = (C_Item and C_Item.GetItemInfoInstant) or GetItemInfoInstant
  if not getInfo then return false end
  local ok, _, _, _, _, _, classID = pcall(getInfo, itemID)
  return ok and (classID == 2 or classID == 4) or false
end

-- Starts one search for itemID: send() is the single game call. It goes out once the item's details are
-- loaded and the throttle is ready.
local function StartSearch(itemID, itemKey, send)
  local p = { sends = 0 }
  pending[itemID] = p
  wanted[itemID] = true
  p.go = function()
    if pending[itemID] ~= p or not isOpen then return end
    p.sends = p.sends + 1
    Trace("send", itemID, p.sends)
    send()
  end
  SendWhenKnown(itemKey, p.go)
end

-- The game sometimes answers a search with nothing although there are listings: "no results", or
-- "more to come" with none loaded. Then the SAME search is sent again, at most MAX_SENDS times in all.
-- This only completes the one search the player's click asked for; nothing else is sent.
local function Incomplete(has, full, quantity)
  if has == nil then return false end          -- the client can't tell; take the answer as it is
  return (not has) or (not full and (quantity or 0) == 0)
end

local function Resend(itemID)
  local p = pending[itemID]
  if p and p.sends < MAX_SENDS then
    Trace("resend", itemID, p.sends)
    AH.WhenReady(p.go)
    return true
  end
  return false
end

-- SendSellSearchQuery for the item in a bag slot. Searches every level and suffix of the item;
-- results come through "results".
function AH.SearchSell(itemLocation)
  if not isOpen or not ValidLocation(itemLocation) then return false end
  local key = C_AuctionHouse.GetItemKeyFromItem(itemLocation)
  if type(key) ~= "table" or not key.itemID then return false end
  local itemID = key.itemID
  local pet = key.battlePetSpeciesID
  if pet == 0 then pet = nil end
  local searchKey = C_AuctionHouse.MakeItemKey(itemID, nil, nil, pet)
  local sorts = Sorts(AH.IsCommodity(itemLocation))
  local gear = IsEquipment(itemID) and not AH.IsCommodity(itemLocation)
  Trace("search", itemID, gear and "sell" or "plain",
    string.format("bagkey lvl=%s sfx=%s", tostring(key.itemLevel), tostring(key.itemSuffix)))
  if gear then
    -- Gear: the sell search for every level and suffix, with the key written out as a plain table and
    -- the item sort as a plain number (Buyout = 4). Auctionator's gear search works on WoW: Forever in
    -- exactly this form (15 Dec 2026); a key from MakeItemKey or from the bag item got no answer.
    local gearKey = { itemID = itemID, itemLevel = 0, itemSuffix = 0, battlePetSpeciesID = 0 }
    local gearSorts = { { sortOrder = 4, reverseSort = false } }
    StartSearch(itemID, gearKey, function() C_AuctionHouse.SendSellSearchQuery(gearKey, gearSorts, true) end)
  else
    -- Everything else, stackables included: a plain search for the item.
    StartSearch(itemID, searchKey, function() C_AuctionHouse.SendSearchQuery(searchKey, sorts, true) end)
  end
  return true
end

-- SendSearchQuery for an item key (for example from a browse result); owned auctions separate.
function AH.SearchItem(itemKey)
  if not isOpen or type(itemKey) ~= "table" or not itemKey.itemID then return false end
  Trace("search", itemKey.itemID, "item")
  StartSearch(itemKey.itemID, itemKey, function()
    -- Commodity or not is only known once the item's details are loaded, so decide when sending.
    C_AuctionHouse.SendSearchQuery(itemKey, Sorts(IsCommodityKey(itemKey)), true)
  end)
  return true
end

local function CommodityRows(itemID)
  local rows = {}
  local n = C_AuctionHouse.GetNumCommoditySearchResults(itemID) or 0
  local link = ItemLink(itemID)
  for i = 1, n do
    local r = C_AuctionHouse.GetCommoditySearchResultInfo(itemID, i)
    if type(r) == "table" and r.unitPrice then
      local owned = r.containsOwnerItem and true or false
      local qty = r.quantity or 0
      rows[#rows + 1] = {
        auctionID = r.auctionID,
        ownedAuctionID = owned and r.auctionID or nil,
        owned = owned,
        unit = r.unitPrice,
        buyout = r.unitPrice * qty,
        quantity = qty,
        timeLeft = Band(r.timeLeftSeconds),
        timeLeftSeconds = r.timeLeftSeconds,
        itemID = itemID,
        link = link,
        suffix = 0,
        order = i,
      }
    end
  end
  SortRows(rows)
  local full = CAH("HasFullCommoditySearchResults")
  return rows, (full and full(itemID)) and true or false
end

local function ItemRows(itemKey)
  local rows = {}
  local n = C_AuctionHouse.GetNumItemSearchResults(itemKey) or 0
  for i = 1, n do
    local r = C_AuctionHouse.GetItemSearchResultInfo(itemKey, i)
    if type(r) == "table" then
      local qty = r.quantity or 1
      if qty < 1 then qty = 1 end
      -- buyoutAmount is the price of ONE item, not of the whole auction (17 Dec 2026: 23 x 20s in
      -- Blizzard's browse showed here as 86c = 20s / 23; owned auctions read the same way, see Tabs.lua).
      -- The whole auction costs unit x quantity, and that is what BuyItem sends to PlaceBid.
      -- bidAmount / minBid are assumed per item too, like Tabs.lua does (bids are display only here).
      local unitBuyout = ns.num(r.buyoutAmount)
      if unitBuyout and unitBuyout <= 0 then unitBuyout = nil end
      local unitBid = ns.num(r.bidAmount) or ns.num(r.minBid)
      local owned = r.containsOwnerItem and true or false
      local link = ns.str(r.itemLink)
      local unit = unitBuyout or unitBid or 0
      local buyout = unitBuyout and unitBuyout * qty or nil
      local bid = unitBid and unitBid * qty or nil
      rows[#rows + 1] = {
        auctionID = r.auctionID,
        ownedAuctionID = owned and r.auctionID or nil,
        owned = owned,
        unit = unit,
        buyout = buyout,
        bid = bid,
        bidOnly = (buyout == nil) or nil,
        bidder = r.bidder,
        quantity = qty,
        timeLeft = r.timeLeft,
        itemID = (type(r.itemKey) == "table" and r.itemKey.itemID) or itemKey.itemID,
        link = link,
        suffix = ns.LinkSuffix(link),
        order = i,
      }
    end
  end
  SortRows(rows)
  local full = CAH("HasFullItemSearchResults")
  return rows, (full and full(itemKey)) and true or false
end

local function OnCommodityResults(_, itemID)
  itemID = ns.num(itemID)
  if not itemID or not wanted[itemID] then return end
  local has = Ask("HasSearchResults", C_AuctionHouse.MakeItemKey(itemID))
  local full = Ask("HasFullCommoditySearchResults", itemID)
  local qty = Ask("GetCommoditySearchResultsQuantity", itemID)
  Trace("results-c", itemID, tostring(has) .. "/" .. tostring(full), qty)
  if pending[itemID] and Incomplete(has, full, qty) and Resend(itemID) then return end
  pending[itemID] = nil
  local rows, complete = CommodityRows(itemID)
  Fire("results", C_AuctionHouse.MakeItemKey(itemID), "commodity", rows, complete)
end
ns.On("COMMODITY_SEARCH_RESULTS_UPDATED", OnCommodityResults)
ns.On("COMMODITY_SEARCH_RESULTS_ADDED", OnCommodityResults)

local function OnItemResults(event, itemKey)
  Trace(event == "ITEM_SEARCH_RESULTS_ADDED" and "ev-item-added" or "ev-item",
    type(itemKey) == "table" and itemKey.itemID or type(itemKey),
    type(itemKey) == "table" and itemKey.itemLevel or nil,
    type(itemKey) == "table" and itemKey.itemSuffix or nil)
  if type(itemKey) ~= "table" or not itemKey.itemID or not wanted[itemKey.itemID] then return end
  local id = itemKey.itemID
  local has = Ask("HasSearchResults", itemKey)
  local full = Ask("HasFullItemSearchResults", itemKey)
  local qty = Ask("GetItemSearchResultsQuantity", itemKey)
  Trace("results-i", id, tostring(has) .. "/" .. tostring(full), qty)
  if pending[id] and Incomplete(has, full, qty) and Resend(id) then return end
  pending[id] = nil
  local rows, complete = ItemRows(itemKey)
  Fire("results", itemKey, "item", rows, complete)
end
ns.On("ITEM_SEARCH_RESULTS_UPDATED", OnItemResults)
ns.On("ITEM_SEARCH_RESULTS_ADDED", OnItemResults)

-- SendBrowseQuery. query = {searchString=, minLevel=, maxLevel=, filters={...}, itemClassFilters={...},
-- sorts=?}. Results come through "browse": fn(rows, complete), all rows so far each time.
function AH.Browse(query)
  if not isOpen then return false end
  query = type(query) == "table" and query or {}
  local q = {
    searchString = query.searchString or "",
    sorts = query.sorts or BrowseSorts(),
    filters = query.filters or {},
    itemClassFilters = query.itemClassFilters or {},
  }
  if query.minLevel then q.minLevel = query.minLevel end
  if query.maxLevel then q.maxLevel = query.maxLevel end
  browsing = true
  AH.WhenReady(function()
    Trace("browse", q.searchString)
    C_AuctionHouse.SendBrowseQuery(q)
  end)
  return true
end

-- RequestMoreBrowseResults, when the game has more.
function AH.MoreBrowse()
  if not isOpen or not browsing then return false end
  local full = CAH("HasFullBrowseResults")
  if full and full() then return false end
  AH.WhenReady(function()
    C_AuctionHouse.RequestMoreBrowseResults()
  end)
  return true
end

local function OnBrowse()
  if not browsing then return end
  local results = C_AuctionHouse.GetBrowseResults() or {}
  local rows = {}
  for _, r in ipairs(results) do
    if type(r) == "table" and type(r.itemKey) == "table" then
      rows[#rows + 1] = {
        itemKey = r.itemKey,
        itemID = r.itemKey.itemID,
        minPrice = r.minPrice,
        totalQuantity = r.totalQuantity,
        containsOwner = r.containsOwnerItem and true or false,
      }
    end
  end
  local full = CAH("HasFullBrowseResults")
  Fire("browse", rows, (full and full()) and true or false)
end
ns.On("AUCTION_HOUSE_BROWSE_RESULTS_UPDATED", OnBrowse)
ns.On("AUCTION_HOUSE_BROWSE_RESULTS_ADDED", OnBrowse)
ns.On("AUCTION_HOUSE_BROWSE_FAILURE", function()
  if browsing then Fire("error", "The auction house search failed. Try again in a moment.") end
end)

-- QueryOwnedAuctions (one query). The game cancels only auctions it has listed for you; results
-- through "owned".
function AH.LoadOwned()
  if not isOpen then return false end
  AH.WhenReady(function()
    C_AuctionHouse.QueryOwnedAuctions({})
  end)
  return true
end

ns.On("OWNED_AUCTIONS_UPDATED", function() Fire("owned") end)

---------------------------------------------------------------------------------------------------
-- Posting (only from a click)
---------------------------------------------------------------------------------------------------

function AH.IsCommodity(itemLocation)
  if not ValidLocation(itemLocation) then return false end
  local f = CAH("GetItemCommodityStatus")
  if not f then return false end
  local ok, status = pcall(f, itemLocation)
  local E = Enum and Enum.ItemCommodityStatus
  return ok and status == ((E and E.Commodity) or 2)
end

-- Whether the game lets this bag item go on the auction house (a plain getter).
function AH.IsSellItemValid(itemLocation)
  if not ValidLocation(itemLocation) then return false end
  local f = CAH("IsSellItemValid")
  if not f then return true end
  local ok, yes = pcall(f, itemLocation, false)
  return ok and yes and true or false
end

-- The deposit the game will take, or nil. duration 1 | 2 | 3.
function AH.Deposit(itemLocation, duration, quantity)
  if not ValidLocation(itemLocation) then return nil end
  duration, quantity = tonumber(duration), tonumber(quantity)
  if not duration or not quantity or quantity < 1 then return nil end
  local ok, d
  if AH.IsCommodity(itemLocation) then
    local itemID = C_Item and C_Item.GetItemID and C_Item.GetItemID(itemLocation)
    local f = CAH("CalculateCommodityDeposit")
    if not itemID or not f then return nil end
    ok, d = pcall(f, itemID, duration, quantity)
  else
    local f = CAH("CalculateItemDeposit")
    if not f then return nil end
    ok, d = pcall(f, itemLocation, duration, quantity)
  end
  if ok and type(d) == "number" then return d end
  return nil
end

local function SamePost(p, loc, duration, quantity, unit)
  if not p or p.duration ~= duration or p.quantity ~= quantity or p.unit ~= unit then return false end
  if p.loc.IsEqualTo then
    local ok, same = pcall(p.loc.IsEqualTo, p.loc, loc)
    return ok and same and true or false
  end
  return p.loc == loc
end

-- Posts one auction (or the game's multi-post of `quantity` identical items) at unitPrice copper per
-- unit. Call ONLY from a click. When the game asks for confirmation (AUCTION_HOUSE_POST_WARNING), the
-- next click on Post with the same details confirms it.
function AH.Post(itemLocation, duration, quantity, unitPrice)
  if not isOpen then return false, "The auction house is closed." end
  if not ValidLocation(itemLocation) then return false, "That item is no longer in your bags." end
  duration = tonumber(duration)
  quantity = floor(tonumber(quantity) or 0)
  unitPrice = floor(tonumber(unitPrice) or 0)
  if duration ~= 1 and duration ~= 2 and duration ~= 3 then return false, "Choose a duration." end
  if quantity < 1 then return false, "Choose a quantity." end
  if unitPrice < 1 then return false, "Enter a price." end
  local valid = CAH("IsSellItemValid")
  if valid then
    local ok, yes = pcall(valid, itemLocation, false)
    if ok and not yes then return false, "This item can't be sold on the auction house." end
  end
  local avail = CAH("GetAvailablePostCount")
  if avail then
    local ok, n = pcall(avail, itemLocation)
    if ok and type(n) == "number" and quantity > n then
      return false, string.format("You can post at most %d.", n)
    end
  end
  local commodity = AH.IsCommodity(itemLocation)

  -- Second click after the game's warning: confirm the same post.
  if pendingPost and pendingPost.warned and SamePost(pendingPost, itemLocation, duration, quantity, unitPrice) then
    local p = pendingPost
    pendingPost = nil
    local ok, err
    if p.commodity then
      local f = CAH("ConfirmPostCommodity")
      if not f then return false, "The game can't confirm this post." end
      ok, err = pcall(f, itemLocation, duration, quantity, unitPrice)
    else
      local f = CAH("ConfirmPostItem")
      if not f then return false, "The game can't confirm this post." end
      ok, err = pcall(f, itemLocation, duration, quantity, nil, unitPrice)
    end
    if not ok then return false, tostring(err) end
    return true
  end

  -- Remembered before the call: the game may send AUCTION_HOUSE_POST_WARNING while it runs.
  local p = {
    loc = itemLocation, duration = duration, quantity = quantity, unit = unitPrice,
    commodity = commodity, warned = false,
  }
  pendingPost = p
  local ok, sent
  if commodity then
    ok, sent = pcall(C_AuctionHouse.PostCommodity, itemLocation, duration, quantity, unitPrice)
  else
    ok, sent = pcall(C_AuctionHouse.PostItem, itemLocation, duration, quantity, nil, unitPrice)
  end
  -- What the call returns is not a verdict: on WoW: Forever PostItem returned false for a post that went
  -- through (14 Dec 2026). The outcome comes from AUCTION_HOUSE_AUCTION_CREATED or the error events.
  if not ok then
    if pendingPost == p then pendingPost = nil end
    return false, tostring(sent)
  end
  return true
end

ns.On("AUCTION_HOUSE_POST_WARNING", function()
  if not pendingPost then return end
  pendingPost.warned = true
  Fire("error", "The game asks you to confirm this post. Click Post again to confirm it.")
end)
-- Anything the game says it refused (a search included) goes in the step log.
ns.On("AUCTION_HOUSE_SHOW_ERROR", function(_, code) Trace("ah-error", code) end)

ns.On("AUCTION_HOUSE_POST_ERROR", function()
  if not pendingPost then return end
  pendingPost = nil
  Fire("error", "The game did not post the auction.")
end)
ns.On("AUCTION_HOUSE_AUCTION_CREATED", function(_, auctionID)
  pendingPost = nil
  Fire("posted", ns.num(auctionID))
end)

---------------------------------------------------------------------------------------------------
-- Cancelling (only from a click)
---------------------------------------------------------------------------------------------------

local function CanCancel(id)
  local f = CAH("CanCancelAuction")
  if not f then return false end
  local ok, yes = pcall(f, id)
  return ok and yes and true or false
end

-- What the game charges to cancel, or nil when it doesn't know the auction yet (see LoadOwned).
function AH.CancelCost(ownedAuctionID)
  local id = tonumber(ownedAuctionID)
  if not id or not CanCancel(id) then return nil end
  local f = CAH("GetCancelCost")
  if not f then return nil end
  local ok, cost = pcall(f, id)
  if ok and type(cost) == "number" then return cost end
  return nil
end

-- Cancels one of your auctions. Call ONLY from a click. When the game hasn't listed your auctions yet,
-- this click loads them instead (one query) and the next click cancels.
function AH.Cancel(ownedAuctionID)
  if not isOpen then return false, "The auction house is closed." end
  local id = tonumber(ownedAuctionID)
  if not id then return false, "That is not your auction." end
  if not CanCancel(id) then
    AH.LoadOwned()
    return false, "Loading your auctions. Click again to cancel."
  end
  local ok, err = pcall(C_AuctionHouse.CancelAuction, id)
  if not ok then return false, tostring(err) end
  return true
end

ns.On("AUCTION_CANCELED", function(_, auctionID)
  Fire("cancelled", ns.num(auctionID))
end)

---------------------------------------------------------------------------------------------------
-- Buying (only from a click)
---------------------------------------------------------------------------------------------------

-- Buys a non-commodity auction at its buyout (PlaceBid). Call ONLY from a click.
function AH.BuyItem(auctionID, buyout)
  if not isOpen then return false, "The auction house is closed." end
  local id, price = tonumber(auctionID), tonumber(buyout)
  if not id or not price or price < 1 then return false, "This auction has no buyout." end
  if GetMoney and GetMoney() < price then return false, "You don't have enough money." end
  local ok, err = pcall(C_AuctionHouse.PlaceBid, id, price)
  if not ok then return false, tostring(err) end
  return true
end

-- Asks the game for the price of `quantity` units (it always sells the cheapest first). The answer
-- comes through "commodityPrice": fn(unitPrice, totalPrice), or "commodityFailed". Call ONLY from a click.
function AH.StartCommodityBuy(itemID, quantity)
  if not isOpen then return false, "The auction house is closed." end
  itemID, quantity = tonumber(itemID), floor(tonumber(quantity) or 0)
  if not itemID or quantity < 1 then return false, "Choose a quantity." end
  commodityBuy = { itemID = itemID, quantity = quantity }
  local ok, err = pcall(C_AuctionHouse.StartCommoditiesPurchase, itemID, quantity)
  if not ok then
    commodityBuy = nil
    return false, tostring(err)
  end
  return true
end

-- Buys what StartCommodityBuy priced. Call ONLY from the buy dialog's accept click.
function AH.ConfirmCommodityBuy(itemID, quantity)
  if not isOpen then return false, "The auction house is closed." end
  itemID, quantity = tonumber(itemID), floor(tonumber(quantity) or 0)
  local p = commodityBuy
  if not p or p.itemID ~= itemID or p.quantity ~= quantity then
    return false, "Ask for the price first."
  end
  commodityBuy = nil
  local ok, err = pcall(C_AuctionHouse.ConfirmCommoditiesPurchase, itemID, quantity)
  if not ok then return false, tostring(err) end
  return true
end

-- Drops a started purchase (the dialog's cancel).
function AH.CancelCommodityBuy()
  if not commodityBuy then return end
  commodityBuy = nil
  local f = CAH("CancelCommoditiesPurchase")
  if f then pcall(f) end
end

ns.On("COMMODITY_PRICE_UPDATED", function(_, unitPrice, totalPrice)
  if not commodityBuy then return end
  Fire("commodityPrice", ns.num(unitPrice), ns.num(totalPrice))
end)
ns.On("COMMODITY_PRICE_UNAVAILABLE", function()
  if not commodityBuy then return end
  commodityBuy = nil
  Fire("commodityFailed", "unavailable")
end)
ns.On("COMMODITY_PURCHASE_SUCCEEDED", function()
  Fire("bought", "commodity")
end)
ns.On("COMMODITY_PURCHASE_FAILED", function()
  Fire("commodityFailed", "failed")
  Fire("error", "The purchase failed.")
end)
ns.On("AUCTION_HOUSE_PURCHASE_COMPLETED", function(_, auctionID)
  Fire("bought", "item", ns.num(auctionID))
end)

---------------------------------------------------------------------------------------------------
-- Full scan
---------------------------------------------------------------------------------------------------

-- ready, secondsLeft. The game allows one full scan every 15 minutes.
function AH.FullScanState()
  local last = tonumber(UIStore().lastFullScan) or 0
  local left = last + FULL_SCAN_COOLDOWN - ns.now()
  if left < 0 then left = 0 end
  return (left == 0 and not scanning), left
end

-- ReplicateItems. Call ONLY from a click. "replicate" fires when the results are there.
function AH.StartFullScan()
  if not isOpen then return false, "The auction house is closed." end
  local ready, left = AH.FullScanState()
  if scanning then return false, "A full scan is already running." end
  if not ready then
    return false, string.format("The next full scan is possible in %d:%02d.", floor(left / 60), left % 60)
  end
  local ok, err = pcall(C_AuctionHouse.ReplicateItems)
  if not ok then return false, tostring(err) end
  UIStore().lastFullScan = ns.now()
  scanning = true
  return true
end

ns.On("REPLICATE_ITEM_LIST_UPDATE", function()
  if not scanning then return end
  scanning = false
  Fire("replicate")
end)

function AH.ReplicateCount()
  local f = CAH("GetNumReplicateItems")
  if not f then return 0 end
  local ok, n = pcall(f)
  return (ok and type(n) == "number") and n or 0
end

-- i counts from 1 to ReplicateCount() (the game's own index is i - 1).
-- {itemID=, quantity=, buyout= copper for the whole auction (0 = none), unit= buyout per unit,
--  bid=, hasAllInfo=, owner=?} or nil.
function AH.ReplicateInfo(i)
  local f = CAH("GetReplicateItemInfo")
  if not f or not tonumber(i) then return nil end
  local ok, name, texture, count, quality, usable, level, levelType, minBid, minIncrement,
    buyout, bidAmount, highBidder, bidderFullName, owner, ownerFullName, saleStatus, itemID,
    hasAllInfo = pcall(f, i - 1)
  if not ok or not itemID then return nil end
  count = count or 0
  buyout = buyout or 0
  local bid = bidAmount
  if not bid or bid == 0 then bid = minBid end
  return {
    itemID = itemID,
    quantity = count,
    buyout = buyout,
    unit = (count > 0 and buyout > 0) and floor(buyout / count) or nil,
    bid = bid,
    hasAllInfo = hasAllInfo and true or false,
    owner = ns.str(owner),
  }
end

-- i counts from 1, as for ReplicateInfo.
function AH.ReplicateLink(i)
  local f = CAH("GetReplicateItemLink")
  if not f or not tonumber(i) then return nil end
  local ok, link = pcall(f, i - 1)
  if ok then return ns.str(link) end
  return nil
end
