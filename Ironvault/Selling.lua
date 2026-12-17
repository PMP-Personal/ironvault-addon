--[[
Ironvault - Selling.lua

The "Ironvault Sell" tab in the auction house (docs/auction-ui-plan.md, stages 2 and 3).

  Left:   your sellable bag items (BagPanel.lua).
  Right:  a compact block at the top: the selected item; "Quantity [ ] of N   Price each [g][s][c]";
          one grey line with the 7-day median (and, only when there are no live listings, a note on
          where the fallback price came from); "Duration [2h][8h][24h]  Deposit  [Post]".
          Below it, filling the rest: the current listings table (cheapest first, yours highlighted)
          or, with the "History" toggle, the price history panel (HistoryPanel.lua). The choice is
          remembered in IronvaultDB.ui.sell.view; the History toggle is hidden when the
          history_panel setting is off. One status line at the bottom. "Refresh" (top right) runs
          the same single search as clicking the selected item's bag icon.

How the price is chosen (it MATCHES the lowest ask, it does not undercut):
  * listings found: the lowest buyout per unit, also when that auction is your own;
  * random-suffix gear: only listings with the same suffix count, never the base item;
  * no listings: Ironvault's newest lowest ask (ns.CurrentLowest) with its age, else the box stays empty.
  Beside it: the 7-day median of the lowest ask and the difference in %. Both are asks, not sales.

Buying a commodity (Alt-right-click a listing): a dialog with a quantity box, filled with every unit other
players list at up to that price; "Get total" asks the game for the price of the typed amount
(StartCommodityBuy), and "Buy" in the next dialog buys it (ConfirmCommodityBuy).
After a post, the next bag item is selected once the game reports the auction created. The big button
then reads "Search" (15 Dec 2026): until the selected item has been searched, a click on it runs the
same single search as Refresh; once the search is sent it reads "Post" again. A Post click within a second
of that Search click is ignored, so a double-click can't search and post at once.

SAFETY (docs/auction-ui-plan.md section 1, docs/auction-ui-contracts.md section 0):
  * Everything that searches, posts, buys or cancels goes through ns.AH (Actions.lua), and only from a
    click: one click on a bag icon, on Refresh or on the big button while it reads "Search" = one search,
    one click on it while it reads "Post" = one post, one accept
    click in a dialog = one cancel / buy / confirm. Selecting the next item after a post does not search.
  * Events.lua records posts, cancels and buys through its own hooks; nothing is recorded here.
  * No timers, no chat output, no globals. Dialogs are ns.UI.Dialog, not the game's popups.
]]

local _, ns = ...
ns.loaded["Selling.lua"] = true

local BAG_W = 236            -- bag panel width
local RIGHT_X = 6 + BAG_W + 10
-- The right side, from the top of the tab (laid out for a ~790 x 480 tab; everything stretches wider).
local ITEM_Y = 38            -- item icon (32 px), name and "N in bags"
local ROW1_MID = 89          -- middle of the "Quantity ... Price each" row
local MEDIAN_Y = 102         -- the grey median line
local NOTE_Y = 116           -- the fallback-price note (empty while live listings set the price)
local ROW2_MID = 146         -- middle of the "Duration ... Deposit ... Post" row
local VIEW_MID = 176         -- middle of the "Current listings / History" toggles
local AREA_TOP = 190         -- the listings table or history panel, from here ...
local AREA_BOTTOM = 34       -- ... down to here; the status line sits below it
local TOGGLE_H = 20
local GREY = 0.6
local DEFAULT_CUT = 0.05

local DURATIONS = {
  { value = 1, text = "2h" },
  { value = 2, text = "8h" },
  { value = 3, text = "24h" },
}
local DUR_TEXT = { [1] = "2h", [2] = "8h", [3] = "24h" }

local floor, max, min = math.floor, math.max, math.min

local S = { cache = {} }     -- the tab's state and widgets

---------------------------------------------------------------------------------------------------
-- Small helpers
---------------------------------------------------------------------------------------------------

local function Setting(key, default)
  if ns.Setting then
    local v = ns.Setting(key)
    if v ~= nil then return v end
  end
  return default
end

local function State()
  return ns.BagPanel.State()
end

local function SetStatus(text, r, g, b)
  if not S.status then return end
  S.status:SetText(text or "")
  S.status:SetTextColor(r or 1, g or 0.82, b or 0)
end

local function Bad(text) SetStatus(text, 1, 0.3, 0.3) end
local function Good(text) SetStatus(text, 0.3, 1, 0.3) end

-- S.dialog:Show(...), with the commodity buy quantity box shown only when withQty is true.
local function ShowDialog(withQty, ...)
  if S.buyQty then
    S.buyQty:ClearFocus()
    S.buyQty:SetShown(withQty and true or false)
  end
  S.dialog:Show(...)
end

-- The selected entry's location, if the slot still holds that item.
local function LiveLocation(e)
  if not e or not e.location then return nil end
  local info = ns.ContainerInfo(e.bag, e.slot)
  if not info or ns.num(info.itemID) ~= e.itemID then return nil end
  local loc = e.location
  if loc.IsValid then
    local ok, valid = pcall(loc.IsValid, loc)
    if not ok or not valid then return nil end
  end
  return loc
end

local function ItemText(e)
  return (e and (e.link or e.name)) or "?"
end

local function TimeLeftText(band)
  local B = Enum and Enum.AuctionHouseTimeLeftBand
  if B then
    if band == B.Short then return SHORT or "Short", 1, 0.3, 0.3 end
    if band == B.Medium then return MEDIUM or "Medium" end
    if band == B.Long then return LONG or "Long" end
    if band == B.VeryLong then return VERY_LONG or "Very long" end
  end
  return "?", GREY, GREY, GREY
end

-- A listing that can be bought outright.
local function Buyable(r)
  if not r.unit or r.unit <= 0 then return false end
  return S.kind == "commodity" or (r.buyout ~= nil and r.buyout > 0)
end

-- Random-suffix gear: only listings with the selected item's suffix.
local function SameSuffix(r)
  local e = S.sel
  if S.kind == "commodity" or not e then return true end
  local s = r.suffix
  if s == nil and r.link then s = ns.LinkSuffix(r.link) end
  if s == nil then return e.suffix == 0 end
  return s == e.suffix
end

---------------------------------------------------------------------------------------------------
-- Price, median, quantity, duration, deposit
---------------------------------------------------------------------------------------------------

local function UpdateMedian()
  local e = S.sel
  if not e then
    S.median:SetText("")
    return
  end
  local src = (e.suffix ~= 0) and "(asks, all suffixes, Blizzard API)" or "(asks, Blizzard API)"
  local med = ns.Median7 and ns.Median7(e.itemID)
  if not med or med <= 0 then
    S.median:SetText("7-day median: no data " .. src)
    return
  end
  local s = "7-day median " .. ns.Money(med) .. " " .. src
  local p = S.price:GetValue()
  if p and p > 0 then
    local pct = floor((p - med) / med * 100 + 0.5)
    s = s .. string.format("     %s%d%% vs median", pct > 0 and "+" or "", pct)
  end
  S.median:SetText(s)
end

local UpdateDeposit      -- forward: the Total / Deposit text beside Post (below)

local function SetPrice(v, note)
  S.settingPrice = true
  S.price:SetValue(v)
  S.settingPrice = false
  S.note:SetText(note or "")
  UpdateMedian()
  if UpdateDeposit then UpdateDeposit() end
end

local function OnPriceChanged()
  if S.settingPrice then return end
  S.priceTouched = true
  S.note:SetText("")       -- the price is the player's now; a fallback note no longer applies
  UpdateMedian()
  if UpdateDeposit then UpdateDeposit() end
end

-- No usable listing: Ironvault's newest lowest ask, labelled with its source and age. The prefix says
-- why ("No listings now: ", "Not searched yet: ", ...).
local function FallbackPrice(prefix)
  local e = S.sel
  if not e then return end
  local suffix = (e.suffix ~= 0) and e.suffix or nil
  -- With a suffix, ns.CurrentLowest answers for that suffix only (never the base item).
  local m, at, src
  if ns.CurrentLowest then
    local _
    m, _, at, src = ns.CurrentLowest(e.itemID, suffix)
  end
  if m and m > 0 then
    local from = (src == "scan") and "your full scan" or "Blizzard API"
    local age = at and max(0, ns.now() - at) or nil
    local note = prefix .. "Ironvault's lowest ask"
    if age then note = note .. " from " .. ns.AgeText(age) end
    note = note .. " (" .. from .. ")"
    if suffix then note = note .. ", suffix match assumed" end
    SetPrice(m, note .. ".")
  else
    SetPrice(nil, prefix .. "no Ironvault price either; type a price.")
  end
end

local function CurrentQty()
  local n = tonumber(S.qty:GetText() or "")
  if n then n = floor(n) end
  return n
end

local function SetQty(n)
  S.settingQty = true
  S.qty:SetText(n and tostring(n) or "")
  S.settingQty = false
end

local function DefaultQty(e)
  if e.commodity then
    if Setting("sell_qty_commodity", "all") == "stack" then
      return max(1, min(e.count, e.maxStack or e.count))
    end
    return e.count
  end
  local n = tonumber(Setting("sell_qty_item", 1)) or 1
  return max(1, min(floor(n), e.count))
end

local function Duration()
  local v = tonumber(S.dur and S.dur:GetValue())
  if v == 1 or v == 2 or v == 3 then return v end
  return 2
end

local function InitialDuration()
  local d = tonumber(State().duration) or tonumber(Setting("sell_duration", 2)) or 2
  if d ~= 1 and d ~= 2 and d ~= 3 then d = 2 end
  return d
end

-- Beside Post: for more than one, the total buyout (quantity x price each), then the game's deposit for
-- the chosen duration. The deposit comes back when the auction sells and is lost if it expires.
UpdateDeposit = function()
  local e = S.sel
  if not e then
    S.deposit:SetText("")
    return
  end
  local q = CurrentQty()
  local loc = LiveLocation(e)
  local d
  if q and q >= 1 and loc and ns.AH.Deposit then d = ns.AH.Deposit(loc, Duration(), q) end
  local text = "Deposit: " .. (d and ns.Money(d) or "?")
  local p = S.price and S.price:GetValue()
  if q and q > 1 and p and p > 0 then
    text = string.format("Total: %s (%d x %s)\n%s", ns.Money(p * q), q, ns.Money(p), text)
  end
  S.deposit:SetText(text)
end

local function OnQtyChanged()
  if S.settingQty then return end
  S.qtyTouched = true
  UpdateDeposit()
end

local function OnDurationChanged(v)
  if S.settingDur then return end
  v = tonumber(v) or Duration()
  if v == 1 or v == 2 or v == 3 then State().duration = v end
  UpdateDeposit()
end

---------------------------------------------------------------------------------------------------
-- Results
---------------------------------------------------------------------------------------------------

local function Plural(n, one, many)
  return string.format("%d %s", n, n == 1 and one or many)
end

-- Cheapest first; listings without a buyout last; otherwise the game's order.
local function Cheaper(a, b)
  local ab, bb = Buyable(a.r), Buyable(b.r)
  if ab ~= bb then return ab end
  if ab and a.r.unit ~= b.r.unit then return a.r.unit < b.r.unit end
  return a.n < b.n
end

local function ShowResults(rows, kind, complete, cachedAt)
  local e = S.sel
  if not e then return end
  S.kind = kind
  local data, hidden, units = {}, 0, 0
  for i, r in ipairs(rows or {}) do
    if SameSuffix(r) then
      data[#data + 1] = { r = r, link = r.link or e.link, n = i }
      units = units + (r.quantity or 0)
    else
      hidden = hidden + 1
    end
  end
  table.sort(data, Cheaper)
  S.data = data

  if #data > 0 then
    S.list:SetEmptyText("")
  elseif complete or cachedAt then
    S.list:SetEmptyText(hidden > 0 and "No one else is selling this suffix."
      or "No one else is selling this.")
  else
    S.list:SetEmptyText("Searching...")
  end
  S.list:SetData(data)

  local parts = {}
  if #data > 0 then
    parts[#parts + 1] = Plural(#data, "listing", "listings") .. ", " .. Plural(units, "unit", "units") .. "."
  end
  if hidden > 0 then parts[#parts + 1] = string.format("%d with another suffix not shown.", hidden) end
  if cachedAt then
    parts[#parts + 1] = "From a search " .. ns.AgeText(max(0, GetTime() - cachedAt))
      .. "; click Refresh to search again."
  end
  SetStatus(table.concat(parts, " "))

  if S.priceTouched then return end
  local low = data[1] and Buyable(data[1].r) and data[1].r or nil   -- sorted: the cheapest buyable is first
  if low then
    SetPrice(low.unit, "")         -- matches the lowest ask (also when it is yours: the table shows that)
  elseif complete or cachedAt then
    FallbackPrice(cachedAt and "No listings at the last search: " or "No listings now: ")
  end
end

local function OnResults(itemKey, kind, rows, complete)
  local e = S.sel
  if not e or not S.root:IsVisible() or S.searchedKey ~= e.key then return end
  local id = type(itemKey) == "table" and itemKey.itemID or itemKey
  if ns.num(id) ~= e.itemID then return end
  S.cache[e.key] = { rows = rows, kind = kind, complete = complete, at = GetTime() }
  ShowResults(rows, kind, complete, nil)
end

---------------------------------------------------------------------------------------------------
-- Selection and searching
---------------------------------------------------------------------------------------------------

-- The big button says "Search" while the selected item hasn't been searched, "Post" once it has: one click
-- on it is still one action (a search, or a post), never both.
local SEARCH_GUARD = 0.5     -- seconds: a Post click this soon after a Search click is ignored (double-clicks;
                             -- 0.5 s is Windows' double-click time; lowered from 1 s on 17 Dec 2026)

local function NeedsSearch()
  return S.sel ~= nil and S.searchedKey ~= S.sel.key
end

local function UpdatePostButton()
  if not S.postBtn then return end
  S.postBtn:SetText(NeedsSearch() and "Search" or "Post")
end

local function ShowItem()
  local e = S.sel
  if not e then
    S.icon:Hide()
    S.name:SetText("Select an item on the left.")
    S.info:SetText("")
    S.ofText:SetText("")
    S.deposit:SetText("")
    S.median:SetText("")
    S.note:SetText("")
    S.postBtn:Disable()
    S.refreshBtn:Disable()
    UpdatePostButton()
    return
  end
  S.icon:SetTexture(e.icon)
  S.icon:Show()
  S.name:SetText(ItemText(e))
  local kind = e.commodity and "commodity, priced per unit" or "item"
  if e.suffix ~= 0 then kind = kind .. ", random suffix" end
  S.info:SetText(string.format("%d in bags (%s)", e.count, kind))
  S.ofText:SetText("of " .. e.count)
  S.postBtn:Enable()
  S.refreshBtn:Enable()
  UpdatePostButton()
end

-- One search for the selected item. Only ever called from a click on its bag icon (or on Refresh,
-- which does the same as that click).
local function Search()
  local e = S.sel
  if not e then return end
  if not ns.AH.IsOpen() then return Bad("The auction house is closed.") end
  local loc = LiveLocation(e)
  if not loc then return Bad("That item moved. Click it again once the bag list has updated.") end
  S.searchedKey = e.key
  S.searchAt = GetTime()
  UpdatePostButton()
  S.data = nil
  S.list:SetEmptyText("Searching...")
  S.list:SetData({})
  if not S.priceTouched then FallbackPrice("Searching; for now: ") end
  SetStatus("")
  local ok, err = ns.AH.SearchSell(loc)
  if ok == false then
    S.searchedKey = nil
    UpdatePostButton()
    S.list:SetEmptyText("Not searched - click Search to try again.")
    Bad("Search not sent: " .. tostring(err or "the game refused"))
  end
end

local function OnSelect(e, byClick)
  local changed = (e and e.key) ~= (S.sel and S.sel.key)
  S.sel = e
  if changed then
    S.qtyTouched = false
    S.searchedKey = nil
    S.kind, S.data = nil, nil
    S.pendingBuy = nil
    S.dialog:Hide()
  end
  if changed or byClick then S.priceTouched = false end
  ShowItem()
  if S.hist then S.hist:SetItem(e and e.itemID or nil, e and e.suffix or nil) end
  if not e then
    S.list:SetEmptyText("Select an item on the left.")
    S.list:SetData({})
    SetPrice(nil, "")
    S.median:SetText("")
    return
  end
  State().lastItem = e.itemID
  if changed then SetQty(DefaultQty(e)) end
  UpdateDeposit()
  if byClick then
    Search()
    return
  end
  -- Selected without a click on the item (after posting, or when the tab opens): no query.
  local c = S.cache[e.key]
  if c then
    S.searchedKey = e.key
    UpdatePostButton()
    ShowResults(c.rows, c.kind, c.complete, c.at)
  else
    S.list:SetEmptyText("Not searched yet - click Search.")
    S.list:SetData({})
    SetStatus("")
    if not S.priceTouched then FallbackPrice("Not searched yet: ") end
  end
end

-- The Refresh button: exactly what a click on the selected item's bag icon does (one search).
local function RefreshClick()
  local e = S.bag and S.bag:Selected() or nil
  if not e then return Bad("Select an item on the left first.") end
  S.bag:Select(e, true)
end

-- The bags changed; e is the selected item read again (nil when it is gone).
local function OnRefresh(e)
  if not e then
    if S.sel then OnSelect(nil, false) end
    local last = State().lastItem
    if last and S.bag then S.bag:SelectByItemID(last) end
    return
  end
  S.sel = e
  ShowItem()
  local q = CurrentQty()
  if not S.qtyTouched then
    SetQty(DefaultQty(e))
  elseif q and q > e.count then
    SetQty(e.count)
  end
  UpdateDeposit()
end

---------------------------------------------------------------------------------------------------
-- Posting
---------------------------------------------------------------------------------------------------

-- Net per unit after the auction house cut and what a merchant pays, when the first is lower.
local function BelowVendor(e, price)
  if not Setting("sell_warn_below_vendor", false) then return nil end
  local vendor = ns.VendorSellPrice and ns.VendorSellPrice(e.itemID)
  if not vendor or vendor <= 0 then return nil end
  local cut = (type(ns.prices) == "table" and tonumber(ns.prices.cut)) or DEFAULT_CUT
  local net = floor(price * (1 - cut))
  if net < vendor then return net, vendor end
  return nil
end

local function PostNow(a)
  if not ns.AH.IsOpen() then return Bad("The auction house is closed.") end
  if not LiveLocation(a.e) then return Bad("That item moved. Click it again once the bag list has updated.") end
  local ok, err = ns.AH.Post(a.loc, a.duration, a.qty, a.price)
  if not ok then return Bad("Not posted: " .. tostring(err or "the game refused")) end
  State().duration = a.duration
  -- The next item is selected when the game says the auction exists ("posted"), not here: when the game
  -- first wants the post confirmed (Actions.lua: click Post again), this item must stay selected, or that
  -- second click would post the next item instead.
  a.nextKey = S.bag and S.bag:NextKey(a.e.key) or nil
  S.posting = a
  SetStatus(string.format("Posting %d x %s at %s each, %s...", a.qty, a.e.name, ns.Money(a.price),
    DUR_TEXT[a.duration] or "?"))
end

-- The game created the auction of our last post: report it and select the next item (no search).
local function OnPosted()
  local a = S.posting
  if not a then return end
  S.posting = nil
  local msg = string.format("Posted %d x %s at %s each, %s.", a.qty, a.e.name, ns.Money(a.price),
    DUR_TEXT[a.duration] or "?")
  if Setting("sell_next_after_post", true) and S.bag then
    local moved = false
    if S.sel and S.sel.key == a.e.key then
      S.bag:SelectNext()
      moved = true
    elseif not S.sel and a.nextKey then
      S.bag:SelectByKey(a.nextKey)       -- the posted item left the bags before the game's answer
      moved = true
    end
    if moved and S.sel and S.sel.key ~= a.e.key then
      msg = msg .. " Next: " .. S.sel.name .. " (click Search, then Post)."
    end
  end
  Good(msg)
end

local function PostClick()
  local e = S.sel
  if not e then return end
  if not ns.AH.IsOpen() then return Bad("The auction house is closed.") end
  -- Not searched yet: this click is the search (what Refresh does), not a post.
  if NeedsSearch() then return RefreshClick() end
  if S.searchAt and GetTime() - S.searchAt < SEARCH_GUARD then
    return Bad("Wait for the search results, then click Post.")
  end
  local loc = LiveLocation(e)
  if not loc then return Bad("That item moved. Click it again once the bag list has updated.") end
  local price = S.price:GetValue()
  if not price or price <= 0 then return Bad("Type a price first.") end
  local qty = CurrentQty()
  if not qty or qty < 1 or qty > e.count then
    return Bad(string.format("The quantity must be 1 to %d.", e.count))
  end
  local a = { e = e, loc = loc, duration = Duration(), qty = qty, price = price }
  local net, vendor = BelowVendor(e, price)
  if net then
    ShowDialog(false, string.format(
      "After the auction house cut you get %s each for %s, but a merchant pays %s each.\n\nPost anyway?",
      ns.Money(net), ItemText(e), ns.Money(vendor)),
      "Post anyway", function() ns.Safe("sell post", PostNow, a) end, "Don't post")
    return
  end
  PostNow(a)
end

---------------------------------------------------------------------------------------------------
-- Cancelling and buying from the results list
---------------------------------------------------------------------------------------------------

local function CancelRow(r)
  local e = S.sel
  local id = r.ownedAuctionID or r.auctionID
  if not id then return Bad("The game gave no auction id for that listing.") end
  local cost = ns.AH.CancelCost and ns.AH.CancelCost(id)
  local costText
  if cost then
    costText = "The game charges " .. ns.Money(cost) .. " to cancel it."
  else
    costText = "The game did not say what cancelling costs."
  end
  local name = ItemText(e)
  ShowDialog(false, string.format("Cancel your auction of %d x %s at %s each?\n\n%s",
      r.quantity or 1, name, ns.Money(r.unit or 0), costText),
    "Cancel auction", function()
      ns.Safe("sell cancel", function()
        local ok, err = ns.AH.Cancel(id)
        if ok then
          Good("Cancel sent for your auction of " .. name .. ". Click Refresh to search again.")
        else
          Bad("Not cancelled: " .. tostring(err or "the game refused"))
        end
      end)
    end, "Keep it")
end

local function BuyCommodity(r)
  local e = S.sel
  if not r.unit or r.unit <= 0 then return Bad("That listing has no price.") end
  -- The amount starts at everything other players list at up to this listing's price (the game sells
  -- the cheapest first anyway); the player can type a smaller or larger amount in the dialog.
  local qty = 0
  for _, d in ipairs(S.data or {}) do
    local x = d.r
    if not x.owned and x.unit and x.unit <= r.unit then qty = qty + (x.quantity or 0) end
  end
  if qty <= 0 then return Bad("Nothing from other players at that price.") end
  local itemID, name = e.itemID, ItemText(e)
  S.buyQty:SetText(tostring(qty))
  -- At most three lines, so the quantity box below the text stays clear of it (see Build).
  ShowDialog(true, string.format(
      "Buy %s: how many units?\nOthers list %d at up to %s each.\nCheapest first. Get total only asks the price.",
      name, qty, ns.Money(r.unit)),
    "Get total", function()
      ns.Safe("sell commodity start", function()
        local n = tonumber(S.buyQty:GetText() or "")
        n = n and floor(n)
        if not n or n < 1 then
          return Bad("Type how many units to buy. Alt-right-click the listing again.")
        end
        S.pendingBuy = { itemID = itemID, qty = n, name = name }
        SetStatus("Asking the game for the total price...")
        local ok, err = ns.AH.StartCommodityBuy(itemID, n)
        if not ok then
          S.pendingBuy = nil
          Bad("Not started: " .. tostring(err or "the game refused"))
        end
      end)
    end, "Close")
end

local function OnCommodityPrice(unitPrice, totalPrice)
  local p = S.pendingBuy
  if not p or not S.root:IsVisible() then return end
  ShowDialog(false, string.format(
      "Buy %d x %s for %s in total (about %s each)?\n\n"
      .. "The game sells the cheapest units first. This click buys.",
      p.qty, p.name, ns.Money(totalPrice or 0), ns.Money(unitPrice or 0)),
    "Buy", function()
      ns.Safe("sell commodity confirm", function()
        if S.pendingBuy ~= p then return end
        S.pendingBuy = nil
        local ok, err = ns.AH.ConfirmCommodityBuy(p.itemID, p.qty)
        if ok then
          Good(string.format("Bought %d x %s. Click Refresh to search again.", p.qty, p.name))
        else
          Bad("Not bought: " .. tostring(err or "the game refused"))
        end
      end)
    end, "Cancel", function()
      ns.Safe("sell commodity cancel", function()
        if S.pendingBuy == p then
          S.pendingBuy = nil
          if ns.AH.CancelCommodityBuy then ns.AH.CancelCommodityBuy() end
        end
        SetStatus("Purchase cancelled. Nothing was bought.")
      end)
    end)
end

local function OnCommodityFailed()
  if not S.pendingBuy then return end
  S.pendingBuy = nil
  S.dialog:Hide()
  Bad("The game could not price or complete that purchase. Click Refresh to search again.")
end

local function BuyItem(r)
  if not r.auctionID or not r.buyout or r.buyout <= 0 then
    return Bad("That auction has no buyout price; bidding is not offered here.")
  end
  local auctionID, buyout = r.auctionID, r.buyout
  local name = r.link or ItemText(S.sel)
  local count = (r.quantity and r.quantity > 1) and (r.quantity .. " x ") or ""
  ShowDialog(false, string.format("Buy %s%s for %s (its buyout)?\n\nThis click buys it.", count, name, ns.Money(buyout)),
    "Buy", function()
      ns.Safe("sell buy item", function()
        local ok, err = ns.AH.BuyItem(auctionID, buyout)
        if ok then
          Good("Bought " .. count .. name .. ". Click Refresh to search again.")
        else
          Bad("Not bought: " .. tostring(err or "the game refused"))
        end
      end)
    end, "Close")
end

local function OnRowClick(d, button)
  ns.Safe("sell row click", function()
    local r = d and d.r
    if not r or not S.sel then return end
    if button == "RightButton" then
      if r.owned then return CancelRow(r) end
      if IsAltKeyDown() then
        if S.kind == "commodity" then return BuyCommodity(r) end
        return BuyItem(r)
      end
      return SetStatus("Alt-right-click buys. Right-click cancels your own auctions only.")
    end
    if button == "LeftButton" and r.unit and r.unit > 0 then
      SetPrice(r.unit, "")
      SetStatus("Price copied from that listing.")
      S.priceTouched = true
    end
  end)
end

---------------------------------------------------------------------------------------------------
-- Layout
---------------------------------------------------------------------------------------------------

local RESULT_COLUMNS = {
  { key = "unit", title = "Price each", width = 160, align = "RIGHT",
    text = function(d)
      local r = d.r
      if Buyable(r) then return ns.Money(r.unit) end
      if r.bid and r.bid > 0 then return "bid " .. ns.Money(r.bid), GREY, GREY, GREY end
      return "?", GREY, GREY, GREY
    end },
  { key = "quantity", title = "Quantity", width = 100, align = "RIGHT",
    text = function(d) return tostring(d.r.quantity or 1) end },
  { key = "timeLeft", title = "Time left", width = 130, align = "CENTER",
    text = function(d) return TimeLeftText(d.r.timeLeft) end },
  { key = "owned", title = "Yours", width = 70, align = "CENTER",
    text = function(d)
      if d.r.owned then return "Yours", 1, 0.82, 0 end
      return ""
    end },
}

-- What a click on a listing does; shown as a tooltip on the table header and on the "?" button.
local HELP_LINES = {
  "Left-click a listing: use its price.",
  "Right-click one of yours: cancel it (the game's cancel cost is shown first).",
  "Alt-right-click a listing: buy it (a dialog asks first).",
  "Yours are highlighted. Cheapest first. These are asks, not sales.",
}

local function ShowHelp(owner)
  if not GameTooltip then return end
  GameTooltip:SetOwner(owner, "ANCHOR_TOPRIGHT")
  GameTooltip:SetText("Current listings", 1, 0.82, 0)
  for _, line in ipairs(HELP_LINES) do GameTooltip:AddLine(line, 1, 1, 1, true) end
  GameTooltip:Show()
end

local function HideHelp(owner)
  if GameTooltip and GameTooltip:GetOwner() == owner then GameTooltip:Hide() end
end

-- A row of small buttons of which one is selected (highlight locked). Only a click calls onChange;
-- obj:SetValue(v) just shows the choice. obj.buttons[value], obj.first, obj.last.
local function Toggles(parent, options, onChange)
  local obj = { buttons = {} }
  local prev
  for _, o in ipairs(options) do
    local value = o.value
    local b = ns.UI.Button(parent, o.text, o.width or 40, function()
      obj:SetValue(value)
      if onChange then onChange(value) end
    end)
    b:SetHeight(TOGGLE_H)
    if prev then b:SetPoint("LEFT", prev, "RIGHT", 2, 0) else obj.first = b end
    obj.buttons[value] = b
    prev = b
  end
  obj.last = prev

  function obj:SetValue(v)
    self.value = v
    for val, b in pairs(self.buttons) do
      if val == v then
        b:LockHighlight()
        if GameFontHighlightSmall then b:SetNormalFontObject(GameFontHighlightSmall) end
      else
        b:UnlockHighlight()
        if GameFontNormalSmall then b:SetNormalFontObject(GameFontNormalSmall) end
      end
    end
  end

  function obj:GetValue()
    return self.value
  end

  return obj
end

local function PlaceInArea(f)
  f:ClearAllPoints()
  f:SetPoint("TOPLEFT", S.root, "TOPLEFT", RIGHT_X, -AREA_TOP)
  f:SetPoint("BOTTOMRIGHT", S.root, "BOTTOMRIGHT", -6, AREA_BOTTOM)
end

-- Shows the listings table or the history panel. History needs the history_panel setting; while that is
-- off the History toggle is hidden and the listings show (the remembered choice is kept).
local function ApplyView()
  local allowed = Setting("history_panel", true) and true or false
  if allowed and not S.hist and ns.HistoryPanel and ns.HistoryPanel.Create then
    local h = ns.HistoryPanel.Create(S.root)
    if h then
      PlaceInArea(h.frame)
      S.hist = h
      if S.sel then h:SetItem(S.sel.itemID, S.sel.suffix) end
    end
  end
  local canHistory = allowed and S.hist ~= nil
  local view = (canHistory and State().view == "history") and "history" or "listings"
  S.views.buttons.history:SetShown(canHistory)
  S.views:SetValue(view)
  S.listPanel:SetShown(view == "listings")
  S.helpBtn:SetShown(view == "listings")
  if S.hist then
    S.hist.frame:SetShown(view == "history")
    -- Re-read on showing, so a post made since the item was selected is listed.
    if view == "history" and S.sel then S.hist:SetItem(S.sel.itemID, S.sel.suffix) end
  end
end

local function OnViewChanged(v)
  if v ~= "history" then v = "listings" end
  State().view = v
  ApplyView()
end

local function Label(text, size)
  local t = ns.UI.Text(S.root, size or "normal")
  t:SetText(text)
  return t
end

-- A one-line text across the right side, its top y px below the tab's top.
local function Line(y, size)
  local t = ns.UI.Text(S.root, size or "small")
  t:SetPoint("TOPLEFT", S.root, "TOPLEFT", RIGHT_X, -y)
  t:SetPoint("RIGHT", S.root, "RIGHT", -10, 0)
  t:SetJustifyH("LEFT")
  t:SetWordWrap(false)
  return t
end

local function Build(root)
  local UI = ns.UI
  S.root = root

  -- Header: title, Refresh and the full scan button.
  local title = Label("Ironvault Sell", "large")
  title:SetPoint("TOPLEFT", root, "TOPLEFT", 10, -8)
  S.refreshBtn = UI.Button(root, "Refresh", 80, function() ns.Safe("sell refresh click", RefreshClick) end)
  local scan
  if ns.FullScan and ns.FullScan.Button then   -- it hides itself when the full_scan setting is off
    scan = ns.FullScan.Button(root)
    if scan and scan.SetPoint then
      scan:ClearAllPoints()
      scan:SetPoint("TOPRIGHT", root, "TOPRIGHT", -8, -4)
    else
      scan = nil
    end
  end
  if scan then
    S.refreshBtn:SetPoint("RIGHT", scan, "LEFT", -8, 0)
  else
    S.refreshBtn:SetPoint("TOPRIGHT", root, "TOPRIGHT", -8, -7)
  end

  S.dialog = UI.Dialog(root, "Ironvault")
  -- The commodity buy quantity, shown on the dialog for the buy step only (ShowDialog). UI.Dialog centres
  -- its box 20 px above the middle of the tab and makes it at least 150 px high; with at most three lines
  -- of text this spot lies between the text and the buttons.
  local cover = S.dialog.frame
  S.buyQty = UI.Edit(cover, 70, nil)
  S.buyQty:SetNumeric(true)
  S.buyQty:SetMaxLetters(7)
  S.buyQty:SetFrameLevel(cover:GetFrameLevel() + 10)
  S.buyQty:SetPoint("CENTER", cover, "CENTER", 40, -5)
  local buyQtyLabel = UI.Text(S.buyQty, "normal")
  buyQtyLabel:SetPoint("RIGHT", S.buyQty, "LEFT", -10, 0)
  buyQtyLabel:SetText("Units to buy")
  S.buyQty:Hide()

  -- Selected item: icon, name, "N in bags".
  S.icon = root:CreateTexture(nil, "ARTWORK")
  S.icon:SetSize(32, 32)
  S.icon:SetPoint("TOPLEFT", root, "TOPLEFT", RIGHT_X, -ITEM_Y)
  S.name = UI.Text(root, "normal")
  S.name:SetPoint("TOPLEFT", S.icon, "TOPRIGHT", 8, -1)
  S.name:SetPoint("RIGHT", root, "RIGHT", -10, 0)
  S.name:SetJustifyH("LEFT")
  S.name:SetWordWrap(false)
  S.info = UI.Text(root, "small")
  S.info:SetPoint("TOPLEFT", S.name, "BOTTOMLEFT", 0, -4)
  S.info:SetPoint("RIGHT", root, "RIGHT", -10, 0)
  S.info:SetJustifyH("LEFT")
  S.info:SetWordWrap(false)
  S.info:SetTextColor(GREY + 0.2, GREY + 0.2, GREY + 0.2)

  -- Quantity [ ] of N      Price each [g][s][c]
  local qtyLabel = Label("Quantity")
  qtyLabel:SetPoint("LEFT", root, "TOPLEFT", RIGHT_X, -ROW1_MID)
  S.qty = UI.Edit(root, 50, function() ns.Safe("sell quantity", OnQtyChanged) end)
  S.qty:SetPoint("LEFT", qtyLabel, "RIGHT", 10, 0)
  S.ofText = UI.Text(root, "small")
  S.ofText:SetPoint("LEFT", S.qty, "RIGHT", 6, 0)

  local priceLabel = Label("Price each")
  priceLabel:SetPoint("LEFT", root, "TOPLEFT", RIGHT_X + 186, -ROW1_MID)
  S.price = UI.MoneyInput(root, function() ns.Safe("sell price", OnPriceChanged) end)
  S.price.frame:SetPoint("LEFT", priceLabel, "RIGHT", 6, 0)

  -- One grey line: the 7-day median and % vs median. Below it, only when no live listing set the price,
  -- where the fallback price came from.
  S.median = Line(MEDIAN_Y, "small")
  S.median:SetTextColor(GREY, GREY, GREY)
  S.note = Line(NOTE_Y, "small")
  S.note:SetTextColor(0.85, 0.7, 0.4)

  -- Duration [2h][8h][24h]   Deposit: X          [Post]
  local durLabel = Label("Duration")
  durLabel:SetPoint("LEFT", root, "TOPLEFT", RIGHT_X, -ROW2_MID)
  S.dur = Toggles(root, DURATIONS, function(v) ns.Safe("sell duration", OnDurationChanged, v) end)
  S.dur.first:SetPoint("LEFT", durLabel, "RIGHT", 10, 0)
  S.settingDur = true
  S.dur:SetValue(InitialDuration())
  S.settingDur = false

  S.deposit = UI.Text(root, "normal")
  S.deposit:SetPoint("LEFT", S.dur.last, "RIGHT", 24, 0)
  S.deposit:SetWordWrap(true)          -- two lines for a stack: Total, then Deposit
  S.deposit:SetJustifyH("RIGHT")

  S.postBtn = UI.Button(root, "Post", 120, function() ns.Safe("sell post click", PostClick) end)
  S.postBtn:SetHeight(28)
  S.postBtn:SetPoint("RIGHT", root, "TOPRIGHT", -10, -ROW2_MID)
  S.deposit:SetPoint("RIGHT", S.postBtn, "LEFT", -12, 0)

  -- Current listings / History toggles, and "?" for what a click on a listing does.
  S.views = Toggles(root, {
    { value = "listings", text = "Current listings", width = 120 },
    { value = "history", text = "History", width = 80 },
  }, function(v) ns.Safe("sell view", OnViewChanged, v) end)
  S.views.first:SetPoint("LEFT", root, "TOPLEFT", RIGHT_X, -VIEW_MID)

  S.helpBtn = UI.Button(root, "?", 22, nil)
  S.helpBtn:SetHeight(TOGGLE_H)
  S.helpBtn:SetPoint("RIGHT", root, "TOPRIGHT", -10, -VIEW_MID)
  S.helpBtn:HookScript("OnEnter", function(self) ns.Safe("sell help", ShowHelp, self) end)
  S.helpBtn:HookScript("OnLeave", function(self) ns.Safe("sell help", HideHelp, self) end)

  -- The listings table, filling the rest of the right side.
  S.listPanel = UI.Panel(root)
  PlaceInArea(S.listPanel)
  S.list = UI.List(S.listPanel, RESULT_COLUMNS, 16, OnRowClick)
  S.list.frame:SetPoint("TOPLEFT", S.listPanel, "TOPLEFT", 4, -4)
  S.list.frame:SetPoint("BOTTOMRIGHT", S.listPanel, "BOTTOMRIGHT", -4, 4)
  S.list:SetHighlight(function(d) return d and d.r and d.r.owned and true or false end)
  S.list:SetEmptyText("Select an item on the left.")
  -- Hovering the column titles shows the same help as "?".
  local header = CreateFrame("Frame", nil, S.list.frame)
  header:SetPoint("TOPLEFT", S.list.frame, "TOPLEFT", 0, 0)
  header:SetPoint("TOPRIGHT", S.list.frame, "TOPRIGHT", 0, 0)
  header:SetHeight(18)
  header:EnableMouse(true)
  header:SetScript("OnEnter", function(self) ns.Safe("sell help", ShowHelp, self) end)
  header:SetScript("OnLeave", function(self) ns.Safe("sell help", HideHelp, self) end)

  -- One status line at the bottom of the right side (posting, errors, what the search found).
  S.status = UI.Text(root, "small")
  S.status:SetPoint("BOTTOMLEFT", root, "BOTTOMLEFT", RIGHT_X, 8)
  S.status:SetPoint("BOTTOMRIGHT", root, "BOTTOMRIGHT", -10, 8)
  S.status:SetJustifyH("LEFT")
  if S.status.SetMaxLines then S.status:SetMaxLines(2) end

  -- The history panel (setting) and the remembered view.
  ApplyView()
  if ns.OnSettingChanged then
    ns.OnSettingChanged("history_panel", function()
      ns.Safe("sell history setting", ApplyView)
    end)
  end

  -- Bag panel last: its first refresh selects the item used last time (without searching).
  S.bag = ns.BagPanel.Create(root, BAG_W, OnSelect, OnRefresh)
  S.bag.frame:SetPoint("TOPLEFT", root, "TOPLEFT", 6, -30)
  S.bag.frame:SetPoint("BOTTOMLEFT", root, "BOTTOMLEFT", 6, 6)

  ShowItem()

  -- Auction house callbacks (results of our own searches, the two-step commodity buy, errors).
  local AH = ns.AH
  AH.Subscribe("results", function(...) ns.Safe("sell results", OnResults, ...) end)
  AH.Subscribe("commodityPrice", function(...) ns.Safe("sell commodity price", OnCommodityPrice, ...) end)
  AH.Subscribe("commodityFailed", function() ns.Safe("sell commodity failed", OnCommodityFailed) end)
  AH.Subscribe("posted", function() ns.Safe("sell posted", OnPosted) end)
  AH.Subscribe("closed", function()
    ns.Safe("sell closed", function()
      S.pendingBuy = nil
      S.posting = nil
      S.searchedKey = nil
      UpdatePostButton()
      S.dialog:Hide()
      -- A search still waiting for its answer will not get one now.
      if S.sel and not S.data then S.list:SetEmptyText("Not searched yet - click Search.") end
    end)
  end)
  AH.Subscribe("error", function(...)
    local args = { ... }
    local n = select("#", ...)
    ns.Safe("sell error", function()
      S.posting = nil   -- the post failed, or the game wants it confirmed first: keep this item selected
      if not S.root:IsVisible() then return end
      for i = 1, n do
        if type(args[i]) == "string" and args[i] ~= "" then return Bad("The game said: " .. args[i]) end
      end
    end)
  end)

  -- The bag panel refreshes itself when shown; if the tab is already shown, do it now.
  if root:IsVisible() then S.bag:Refresh() end
end

---------------------------------------------------------------------------------------------------
-- Registration
---------------------------------------------------------------------------------------------------

-- Needs UI.lua, Actions.lua, BagPanel.lua and State.lua (all loaded before this file); without one of them
-- (an update's new file not loaded yet) the tab stays off.
if ns.Tabs and ns.Tabs.Register and ns.UI and ns.AH and ns.BagPanel and ns.ContainerInfo then
  ns.Tabs.Register({
    id = "sell",
    label = "Ironvault Sell",
    order = 1,
    enabled = function() return Setting("sell_tab", true) and true or false end,
    build = function(frame) ns.Safe("sell build", Build, frame) end,
  })
end
