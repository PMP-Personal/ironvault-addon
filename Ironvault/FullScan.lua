--[[
Ironvault - FullScan.lua

The "Full scan" button (on both Ironvault tabs) and the processing of its results.

  * One click on the button calls ns.AH.StartFullScan() (ReplicateItems, in Actions.lua). The game allows
    one every 15 minutes; ns.AH.FullScanState() says when the next one is allowed.
  * When the game answers ("replicate"), every entry is read in batches of BATCH entries per frame
    (C_Timer.After(0) chains: only to spread processing of data already received, never to query or act).
  * Entries whose item data the client has not loaded yet (hasAllInfo == false) are asked for once with
    C_Item.RequestLoadItemDataByID and picked up when ITEM_DATA_LOAD_RESULT / GET_ITEM_INFO_RECEIVED
    arrives. The wait ends when all of them arrived, when the auction house closes, when you click
    "Finish", or when an item event arrives more than WAIT_LIMIT seconds after the wait began. Whatever
    is still missing then is counted as unreadable.
  * The summary per item key is written to IronvaultDB.scan (contract section 7; only the newest scan
    is kept) and to ns.sessionScan for tooltips and the Sell tab during this session.

What the figures are: asks seen on your own auction house at the time of the scan. Not sales.
The kind is a guess: "c" when the item stacks (or an auction holds more than one), "g" for a random
suffix, else "i". Matching the link's suffix id to the feed's `rand` is ASSUMED (as for the tooltips).

SAFETY: no OnUpdate, no tickers, no chat output, no new globals. The only acting call is
ns.AH.StartFullScan(), from the button's click.
]]

local addonName, ns = ...
ns.loaded["FullScan.lua"] = true

local BATCH = 500             -- replicate entries read per frame
local FINAL_BATCH = 1000      -- item keys summarised per frame
local WAIT_LIMIT = 20         -- seconds to wait for missing item data (checked when an item event arrives)
local MAX_REQUESTS = 5000     -- distinct items whose data is requested; beyond that, entries are unreadable
local SERVER_GIVE_UP = 120    -- seconds after which a click may give up on an unanswered request
local NEAR = 1.10             -- "near" = units priced within 10% of the cheapest
local LADDER_LEVELS = 20

local floor, ceil, min = math.floor, math.ceil, math.min

ns.FullScan = ns.FullScan or {}
local FS = ns.FullScan

-- ns.sessionScan = {at =, items = {[key] = {min =, units =}}} once a scan of this session is saved.

local widgets = {}            -- every frame FS.Button made
local scan                    -- the scan in progress, or nil
local note                    -- the last message (result or problem), shown above the idle status

---------------------------------------------------------------------------------------------------
-- Small helpers
---------------------------------------------------------------------------------------------------

local function Enabled()
  if ns.Setting then return ns.Setting("full_scan") ~= false end
  return true
end

local function LastScanAt()
  if type(ns.sessionScan) == "table" and ns.sessionScan.at then return tonumber(ns.sessionScan.at) end
  local s = ns.db and ns.db.scan
  if type(s) == "table" then return tonumber(s.at) end
  return nil
end

local function AgeOf(at)
  local age = ns.now() - at
  if age < 0 then age = 0 end
  if ns.AgeText then return ns.AgeText(age) end
  return floor(age / 60) .. " min ago"
end

local function IdleText()
  local at = LastScanAt()
  local s = at and ("Last full scan " .. AgeOf(at)) or "No full scan yet"
  if ns.AH and ns.AH.FullScanState then
    local ok, ready, left = pcall(ns.AH.FullScanState)
    left = ok and tonumber(left) or nil
    if ok and not ready and left and left > 0 then
      s = s .. string.format(", next in %d min", ceil(left / 60))
    end
  end
  return s
end

local function StatusText()
  local s = scan
  if not s then
    if note then return note .. "\n" .. IdleText() end
    return IdleText()
  end
  if s.phase == "server" then return "Full scan: waiting for the server\n(this can take a minute)" end
  if s.phase == "read" then return string.format("Full scan: reading %d / %d", s.i or 0, s.count or 0) end
  if s.phase == "wait" then
    return string.format("Full scan: waiting for item data,\n%d auctions left (Finish saves now)", s.pendingCount or 0)
  end
  if s.phase == "final" then return string.format("Full scan: saving %d / %d items", s.k or 0, s.keys and #s.keys or 0) end
  return ""
end

local function Update()
  local shown = Enabled()
  local text = StatusText()
  local label = (scan and scan.phase == "wait") and "Finish" or "Full scan"
  for _, w in ipairs(widgets) do
    w:SetShown(shown)
    w.text:SetText(text)
    w.button:SetText(label)
  end
end
FS.Update = Update

-- How many units an item stacks to, or nil when the client doesn't know (yet). Cached per item.
local stackCache = {}
local function StackSize(id)
  local v = stackCache[id]
  if v ~= nil then return v or nil end
  local n
  if C_Item and C_Item.GetItemMaxStackSizeByID then
    local ok, r = pcall(C_Item.GetItemMaxStackSizeByID, id)
    if ok then n = ns.num(r) end
  end
  if not n then
    local get = (C_Item and C_Item.GetItemInfo) or GetItemInfo
    if get then
      local r = { pcall(get, id) }
      if r[1] then n = ns.num(r[9]) end      -- 8th return of GetItemInfo: max stack
    end
  end
  stackCache[id] = n or false
  return n
end

local function Round(x)
  local r = floor(x + 0.5)
  if r < 1 then r = 1 end                     -- a priced auction never reads as 0 (0 means "no price")
  return r
end

---------------------------------------------------------------------------------------------------
-- Reading the entries
---------------------------------------------------------------------------------------------------

-- Counts one auction into its item key. Needs the link for the random suffix; without it, unreadable.
local function Add(s, idx, info, id)
  local link = ns.str(ns.AH.ReplicateLink(idx))
  if not link then
    s.unreadable = s.unreadable + 1
    return
  end
  local suffix = ns.LinkSuffix(link)
  local key = suffix ~= 0 and (id .. ":r" .. suffix) or tostring(id)
  local a = s.agg[key]
  if not a then
    a = { id = id, suffix = suffix, auctions = 0, units = 0, pu = {}, pc = {}, multi = false }
    s.agg[key] = a
  end
  a.auctions = a.auctions + 1
  local qty = ns.num(info.quantity) or 0
  if qty > 0 then
    a.units = a.units + qty
    if qty > 1 then a.multi = true end
    local buyout = ns.num(info.buyout)       -- for the whole auction; auctions without one aren't priced
    if buyout and buyout > 0 then
      local n = #a.pu + 1
      a.pu[n] = buyout / qty
      a.pc[n] = qty
    end
  end
end

local function ReadEntry(s, idx)
  local info = ns.AH.ReplicateInfo(idx)
  local id = type(info) == "table" and ns.num(info.itemID) or nil
  if not id then
    s.unreadable = s.unreadable + 1
    return
  end
  if info.hasAllInfo == false then
    if C_Item and C_Item.DoesItemExistByID and not C_Item.DoesItemExistByID(id) then
      s.unreadable = s.unreadable + 1
      return
    end
    local list = s.pending[id]
    if not list then
      if s.requested >= MAX_REQUESTS or not (C_Item and C_Item.RequestLoadItemDataByID) then
        s.unreadable = s.unreadable + 1
        return
      end
      list = {}
      s.pending[id] = list
      s.requested = s.requested + 1
      pcall(C_Item.RequestLoadItemDataByID, id)
    end
    list[#list + 1] = idx
    s.pendingCount = s.pendingCount + 1
    return
  end
  Add(s, idx, info, id)
end

-- Runs step(s) on the next frame, again while it returns true. Stops when another scan replaced s.
local function Chain(s, step)
  C_Timer.After(0, function()
    if scan ~= s then return end
    local ok, more = pcall(step, s)
    if not ok then
      ns.LogError("fullscan", more)
      scan = nil
      note = "Full scan failed (the error is in Ironvault's log)."
      Update()
      return
    end
    if more then Chain(s, step) end
  end)
end

---------------------------------------------------------------------------------------------------
-- Summary and saving
---------------------------------------------------------------------------------------------------

-- "kind,auctions,units,min,median,near|ladder" and the min (copper per unit, or nil) for one key.
local function Summary(a)
  local kind
  local stack = StackSize(a.id)
  if (stack and stack > 1) or (not stack and a.multi) then
    kind = "c"
  elseif a.suffix ~= 0 then
    kind = "g"
  else
    kind = "i"
  end
  local pu, pc = a.pu, a.pc
  local n = #pu
  if n == 0 then
    return string.format("%s,%d,%d,,,|", kind, a.auctions, a.units), nil
  end
  local order = {}
  for k = 1, n do order[k] = k end
  table.sort(order, function(x, y) return pu[x] < pu[y] end)
  local priced = 0
  for k = 1, n do priced = priced + pc[k] end
  local cheapest = pu[order[1]]
  local half, acc, median, near = priced / 2, 0, nil, 0
  for k = 1, n do
    local j = order[k]
    acc = acc + pc[j]
    if not median and acc >= half then median = pu[j] end
    if pu[j] <= cheapest * NEAR then near = near + pc[j] end
  end
  median = median or pu[order[n]]
  local ladder = ""
  if kind == "c" then
    local levels, counts = {}, {}
    for k = 1, n do
      local j = order[k]
      local u = Round(pu[j])
      local last = #levels
      if last > 0 and levels[last] == u then
        counts[last] = counts[last] + pc[j]
      elseif last < LADDER_LEVELS then
        levels[last + 1] = u
        counts[last + 1] = pc[j]
      else
        break
      end
    end
    local parts = {}
    for k = 1, #levels do parts[k] = levels[k] .. ":" .. counts[k] end
    ladder = table.concat(parts, ",")
  end
  local minC = Round(cheapest)
  return string.format("%s,%d,%d,%d,%d,%d|%s", kind, a.auctions, a.units, minC, Round(median), near, ladder), minC
end

local function Save(s)
  local at = ns.now()   -- server time, as Tooltip.lua and Actions.lua measure ages
  local realm = GetRealmName and ns.str(GetRealmName()) or nil
  local faction = UnitFactionGroup and ns.str((UnitFactionGroup("player"))) or nil
  if ns.db then
    ns.db.scan = {
      format = 1,
      at = at,
      realm = realm,
      faction = faction,
      auctions = s.count,
      unreadable = s.unreadable,
      -- every entry was looked at, and at most 1% could not be read
      complete = (s.unreadable * 100 <= s.count),
      items = s.items,
    }
  end
  ns.sessionScan = { at = at, items = s.session }
  scan = nil
  local keys = #s.keys
  note = string.format("Full scan saved: %d auctions, %d items", s.count, keys)
  if s.unreadable > 0 then note = note .. string.format(", %d unreadable", s.unreadable) end
  note = note .. "."
  Update()
end

local function FinalStep(s)
  local stop = min(s.k + FINAL_BATCH, #s.keys)
  for k = s.k + 1, stop do
    local key = s.keys[k]
    local a = s.agg[key]
    local text, cheapest = Summary(a)
    s.items[key] = text
    s.session[key] = { min = cheapest, units = a.units }
  end
  s.k = stop
  if s.k < #s.keys then
    Update()
    return true
  end
  Save(s)
  return false
end

local function Finish(s)
  if scan ~= s or s.phase == "final" then return end
  s.unreadable = s.unreadable + (s.pendingCount or 0)   -- still missing item data
  s.pending, s.pendingCount = {}, 0
  s.phase = "final"
  s.keys, s.k, s.items, s.session = {}, 0, {}, {}
  for key in pairs(s.agg) do s.keys[#s.keys + 1] = key end
  Update()
  Chain(s, FinalStep)
end

local function ReadStep(s)
  local stop = min(s.i + BATCH, s.count)
  for k = s.i, stop - 1 do
    ReadEntry(s, k + s.base)
  end
  s.i = stop
  if s.i < s.count then
    Update()
    return true
  end
  if s.pendingCount <= 0 then
    Finish(s)
  else
    s.phase = "wait"
    s.waitStart = GetTime()
    Update()
  end
  return false
end

---------------------------------------------------------------------------------------------------
-- Events
---------------------------------------------------------------------------------------------------

local function OnReplicate()
  local s = scan
  if not s or s.phase ~= "server" then return end     -- not ours (another addon's scan) or seen already
  local n = tonumber(ns.AH.ReplicateCount()) or 0
  if n <= 0 then
    scan = nil
    note = "The server returned no auctions; nothing was saved."
    Update()
    return
  end
  s.phase = "read"
  s.count = n
  s.base = 1                    -- ns.AH.ReplicateInfo/ReplicateLink count from 1 (Actions.lua)
  s.i = 0
  s.agg = {}
  s.pending, s.pendingCount, s.requested = {}, 0, 0
  s.unreadable = 0
  Update()
  Chain(s, ReadStep)
end

-- Item data arrived: pick up the auctions that were waiting for it.
local function OnItemData(_, itemID, success)
  local s = scan
  if not s or (s.phase ~= "read" and s.phase ~= "wait") then return end
  local id = ns.num(itemID)
  local list = id and s.pending[id]
  if not list then return end
  s.pending[id] = nil
  for _, idx in ipairs(list) do
    local info = ns.AH.ReplicateInfo(idx)
    if type(info) == "table" and ns.num(info.itemID) == id then
      Add(s, idx, info, id)
    else
      s.unreadable = s.unreadable + 1
    end
  end
  s.pendingCount = s.pendingCount - #list
  if s.phase == "wait" then
    if s.pendingCount <= 0 or GetTime() - (s.waitStart or 0) > WAIT_LIMIT then
      Finish(s)
    else
      Update()
    end
  end
end
ns.On("ITEM_DATA_LOAD_RESULT", OnItemData)
ns.On("GET_ITEM_INFO_RECEIVED", OnItemData)

local function OnClosed()
  local s = scan
  if not s then
    Update()
    return
  end
  if s.phase == "wait" then
    Finish(s)                    -- everything was read; what is still missing is unreadable
  elseif s.phase ~= "final" then
    scan = nil
    note = "Full scan stopped: the auction house closed. Nothing was saved."
    Update()
  end
end

---------------------------------------------------------------------------------------------------
-- The button
---------------------------------------------------------------------------------------------------

local function OnClick()
  local s = scan
  if s then
    if s.phase == "wait" then
      Finish(s)
    elseif s.phase == "server" and GetTime() - s.started > SERVER_GIVE_UP then
      scan = nil
      note = "No answer from the server. Try again later."
      Update()
    end
    return
  end
  if not (ns.AH and ns.AH.IsOpen and ns.AH.IsOpen()) then
    note = "Open the auction house first."
    Update()
    return
  end
  local ready, left = ns.AH.FullScanState()
  if not ready then
    note = string.format("The game allows one full scan every 15 minutes: %d min left.", ceil((tonumber(left) or 0) / 60))
    Update()
    return
  end
  scan = { phase = "server", started = GetTime() }
  local ok, err = ns.AH.StartFullScan()
  if not ok then
    scan = nil
    note = "Full scan not started: " .. tostring(err or "the game refused")
    Update()
    return
  end
  note = nil
  Update()
end

-- A frame with the "Full scan" button and its status text, for either tab. Hidden when the setting is off.
function FS.Button(parent)
  if not ns.UI then return nil end      -- UI.lua missing (the tabs that call this need it too)
  local f = CreateFrame("Frame", nil, parent)
  f:SetSize(300, 28)
  local b = ns.UI.Button(f, "Full scan", 80, function() ns.Safe("fullscan:click", OnClick) end)
  b:SetPoint("LEFT", f, "LEFT", 0, 0)
  local t = ns.UI.Text(f, "small")
  t:SetPoint("LEFT", b, "RIGHT", 6, 0)
  t:SetPoint("RIGHT", f, "RIGHT", 0, 0)
  t:SetJustifyH("LEFT")
  if t.SetWordWrap then t:SetWordWrap(true) end
  f.button, f.text = b, t
  f:HookScript("OnShow", function() ns.Safe("fullscan:show", Update) end)
  widgets[#widgets + 1] = f
  Update()
  return f
end

---------------------------------------------------------------------------------------------------
-- Wiring
---------------------------------------------------------------------------------------------------

if ns.AH and ns.AH.Subscribe then
  ns.AH.Subscribe("replicate", function() ns.Safe("fullscan:replicate", OnReplicate) end)
  ns.AH.Subscribe("closed", function() ns.Safe("fullscan:closed", OnClosed) end)
  ns.AH.Subscribe("show", function()
    if not scan then note = nil end
    ns.Safe("fullscan:show", Update)
  end)
  ns.AH.Subscribe("ready", function()
    if not scan then ns.Safe("fullscan:ready", Update) end
  end)
end

if ns.OnSettingChanged then
  ns.OnSettingChanged("full_scan", function() ns.Safe("fullscan:setting", Update) end)
end
