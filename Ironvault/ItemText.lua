--[[
Ironvault - ItemText.lua

Reads what the game's own tooltip says about items that Blizzard's website data has no page for (much of
the new dungeon loot), so Ironvault's page can show their stats.

  * It runs only when the player clicks "Read item details" in the settings. One click goes through the list once.
  * The list comes from Ironvault (ns.ironvaultWanted in Uses.lua: "itemID,itemID,...").
  * For an item this client hasn't loaded yet, the game is asked for its data (C_Item.RequestLoadItemDataByID,
    what the game itself does when you hover a chat link), at most MAX_WAITING at a time: the next is asked
    for only when an answer arrives (ITEM_DATA_LOAD_RESULT). Nothing is asked for twice in a run.
  * Then C_TooltipInfo.GetItemByID gives the tooltip as plain text lines. Everything is read a second time at
    the end, because the text of an "Equip:" or "Use:" effect may load a moment after the item. That second
    read asks for nothing.
  * Result: IronvaultDB.itemtext[itemID] = { t = time, name =, q = quality, icon = file id, sell = copper,
    lines = { { l = left, r = right, c = "rrggbb", k = line type }, ... } }, or { t = time, none = true } when
    the game has no such item. Saved by the game at logout or /reload like the rest.
  * An entry is dropped at login once Ironvault no longer asks for it (it has it) and it is a day old.

SAFETY: reads only, within the rules in Core.lua. No hooks, no OnUpdate, no tickers, no chat output, nothing
about other players. C_Timer.After only spreads the reading of data already received over frames; it never
asks the game for anything.
]]

local _, ns = ...
ns.loaded["ItemText.lua"] = true

local MAX_WAITING = 10        -- items asked for and not yet answered
local PER_FRAME = 20          -- tooltips read per frame
local MAX_LINES = 40
local DAY = 86400

ns.ItemText = {}
local IT = ns.ItemText

local run                     -- the run in progress, or nil
local note                    -- how the last run ended
local listener                -- fn(text), set by the settings panel

local function Wanted()
  local out = {}
  if type(ns.ironvaultWanted) ~= "string" then return out end
  local have = ns.db and ns.db.itemtext or {}
  for id in ns.ironvaultWanted:gmatch("%d+") do
    id = tonumber(id)
    if id and not have[id] then out[#out + 1] = id end
  end
  return out
end

function IT.Status()
  if run and run.second then return "Checking what was read." end
  if run then
    return string.format("Reading: %d of %d.", run.total - #run.queue - run.waiting - #run.ready, run.total)
  end
  local n = #Wanted()
  if note then return note end
  if n == 0 then return "Nothing to read: Ironvault has the details it needs." end
  return string.format("%d items to read. It takes a minute or so.", n)
end

function IT.CanStart()
  return #Wanted() > 0 and C_TooltipInfo ~= nil and C_TooltipInfo.GetItemByID ~= nil
end

function IT.OnChange(fn) listener = fn end

local function Tell()
  if listener then ns.Safe("itemtext:status", listener, IT.Status()) end
end

local function Hex(colour)
  if type(colour) ~= "table" then return nil end
  local r, g, b = ns.num(colour.r), ns.num(colour.g), ns.num(colour.b)
  if not (r and g and b) then return nil end
  return string.format("%02x%02x%02x", ns.round(r * 255), ns.round(g * 255), ns.round(b * 255))
end

-- The tooltip of one item as plain text, or nil when the game doesn't have it (yet).
local function Read(id)
  local ok, data = pcall(C_TooltipInfo.GetItemByID, id)
  if not ok or type(data) ~= "table" or type(data.lines) ~= "table" then return nil end
  local lines = {}
  for i = 1, math.min(#data.lines, MAX_LINES) do
    local line = data.lines[i]
    local left = ns.str(line.leftText)
    if left and left == RETRIEVING_ITEM_INFO then return nil end
    lines[#lines + 1] = { l = left or "", r = ns.str(line.rightText), c = Hex(line.leftColor), k = ns.num(line.type) }
  end
  if #lines == 0 then return nil end
  local entry = { t = ns.now(), lines = lines }
  local get = (C_Item and C_Item.GetItemInfo) or GetItemInfo
  if get then
    local okI, name, _, quality, _, _, _, _, _, _, icon, sell = pcall(get, id)
    if okI then
      entry.name, entry.q, entry.icon, entry.sell = ns.str(name), ns.num(quality), ns.num(icon), ns.num(sell)
    end
  end
  if not entry.name then return nil end
  return entry
end

local function Finish(r)
  run = nil
  local text = string.format("Read %d items", r.good)
  if r.bad > 0 then text = text .. string.format("; the game had nothing for %d", r.bad) end
  note = text .. ". They reach Ironvault after your next logout or /reload."
  Tell()
end

local Pump

-- Reads what has arrived, PER_FRAME items a frame. The second pass reads every good item once more.
local function ReadSome(r)
  if run ~= r then return end
  for _ = 1, PER_FRAME do
    local id = table.remove(r.ready)
    if not id then break end
    local entry = Read(id)
    if entry then
      if not r.second then
        r.good = r.good + 1
        r.again[#r.again + 1] = id
      end
      ns.db.itemtext[id] = entry
    elseif not r.second then
      r.bad = r.bad + 1
      ns.db.itemtext[id] = { t = ns.now(), none = true }
    end
  end
  if #r.ready == 0 and #r.queue == 0 and r.waiting == 0 then
    if r.second then
      Finish(r)
      return
    end
    r.second, r.ready, r.again = true, r.again, {}
  end
  Tell()
  if #r.ready > 0 or r.second then
    C_Timer.After(0, function() ns.Safe("itemtext:read", ReadSome, r) end)
  else
    r.reading = false
  end
end

local function StartReading(r)
  if r.reading then return end
  r.reading = true
  C_Timer.After(0, function() ns.Safe("itemtext:read", ReadSome, r) end)
end

-- Moves items from the queue: loaded ones are ready to read, others are asked for while fewer than
-- MAX_WAITING are unanswered. Runs from the player's click and from the game's answers only.
Pump = function(r)
  if r.pumping then return end         -- the game may answer inside the request
  r.pumping = true
  while #r.queue > 0 and r.waiting < MAX_WAITING do
    local id = table.remove(r.queue)
    local okC, cached = pcall(C_Item.IsItemDataCachedByID, id)
    local okE, exists = pcall(C_Item.DoesItemExistByID, id)
    if (okC and cached) or (okE and exists == false) then      -- no such item: Read notes that
      r.ready[#r.ready + 1] = id
    else
      r.asked[id] = true
      r.waiting = r.waiting + 1
      if not pcall(C_Item.RequestLoadItemDataByID, id) then
        r.asked[id] = nil
        r.waiting = r.waiting - 1
        r.ready[#r.ready + 1] = id
      end
    end
  end
  r.pumping = false
  if #r.ready > 0 then StartReading(r) end
end

ns.On("ITEM_DATA_LOAD_RESULT", function(_, id)
  local r = run
  id = ns.num(id)
  if not (r and id and r.asked[id]) then return end
  r.asked[id] = nil
  r.waiting = r.waiting - 1
  r.at = GetTime()                    -- the last answer
  r.ready[#r.ready + 1] = id
  StartReading(r)
  Pump(r)
end)

-- One click: go through the list once. A click while a run waits for answers that never came starts afresh
-- with what is still missing.
function IT.Start()
  if not IT.CanStart() then return end
  if run and (run.reading or GetTime() - run.at < 20) then return end
  local list = Wanted()
  local queue = {}
  for i = #list, 1, -1 do queue[#queue + 1] = list[i] end      -- taken from the end: keeps Ironvault's order
  note = nil
  run = { at = GetTime(), total = #list, queue = queue, ready = {}, again = {}, asked = {}, waiting = 0,
          good = 0, bad = 0 }
  Pump(run)
  Tell()
end

ns.On("PLAYER_LOGIN", function()
  local db = ns.db
  if type(db.itemtext) ~= "table" then db.itemtext = {} end
  if type(ns.ironvaultWanted) ~= "string" then return end
  local wanted = {}
  for id in ns.ironvaultWanted:gmatch("%d+") do wanted[tonumber(id)] = true end
  local old = ns.now() - DAY
  for id, e in pairs(db.itemtext) do
    if type(e) ~= "table" or (not wanted[id] and (tonumber(e.t) or 0) < old) then db.itemtext[id] = nil end
  end
end)
