--[[
Ironvault - Rooms.lua

Make room and Loot room (docs/auction-ui-contracts.md section 11.4), which replace KeepOrToss's.

Make room: a window (/iv room, a settings button, and shown on its own when a merchant opens while 2 or
fewer general bag slots are free) listing the stacks in your bags "least useful" first: marked Toss, grey
junk, nothing found, then items with a use; each group by lowest whole-stack value (ns.BestWay's per-item
value, else the vendor price, times the stack). Never listed: your Keep marks, quest items (the game's
quest flag, or a quest reason that makes the verdict keep it), and items the verdict can't judge yet.
Each group sits under a heading that folds it ("Has a use" starts folded). The Sort menu can show one plain
list instead: lowest value, highest value or name (remembered in IronvaultDB.ui.room.sort).
Each row has one button: Sell (while an open merchant buys the item, one stack per click), otherwise Delete
(then Delete again in Ironvault's own dialog, which names the item, the count, why it is suggested and what
it is worth). A right-click on a row opens a small menu: Keep and Toss set your own mark (ns.SetMark),
Delete... opens the same dialog.
Below everything, folded, is "Kept": the stacks in your bags you marked Keep. They are never offered; their
one button, Unmark, only removes your mark.

Loot room: when the loot window opens (or changes) and an item in it won't fit in your bags, a card
beside the loot window offers, best first: combine two part stacks of one item (one click), move a stack
into a profession bag (or the reagent bag) that takes it (one click), delete the least useful stack (two
clicks, as above), then Take (LootSlot for that loot slot, one click). Take is always its own click.

SAFETY (Blizzard's terms come first; contract 11.0, docs/addon-format.md section 1, Core.lua):
  * This is the ONLY file allowed to call C_Container.UseContainerItem, C_Container.PickupContainerItem,
    C_Container.SplitContainerItem, DeleteCursorItem and LootSlot (tests/test_addon_lua.py enforces it).
  * Each of those runs directly inside one button's OnClick (UI.Button -> ns.Safe -> the handler below),
    one action per click: one sale, one move (two PickupContainerItem calls: pick up, put down), one
    delete, or one loot slot. Nothing is queued, chained to a later event, timed or repeated. Events and
    hooks here only refresh what is shown (showing the window or the card on an event is display only).
  * Sell only while a merchant is open (and no mailbox, trade, bank or auction house window, where a bag
    item use means something else). Re-checked on the click itself; never in combat.
  * Delete only from ConfirmDelete, the accept handler of Ironvault's own dialog (UI.Dialog, never a
    StaticPopup), after the Delete click opened it. Refused for anything marked Keep, quest items, items
    the verdict can't judge, and when the slot no longer holds what the dialog named.
  * Moves check that the cursor is empty first, that the target slot can take the stack, and put anything
    left on the cursor back (ClearCursor). In combat no sale, move or delete is done (Take still works).
  * No timers, no OnUpdate, no chat output: messages go to the window's own status line.

Values are Blizzard API auction data (and your own scans) via ns.BestWay, or the game's vendor price; AH
figures are asks, never sale prices.
]]

local _, ns = ...
ns.loaded["Rooms.lua"] = true

local floor, max, min = math.floor, math.max, math.min

local GOLD = { 1, 0.82, 0 }
local GREY = { 0.65, 0.65, 0.65 }
local GOOD = { 0.3, 1, 0.3 }
local BAD = { 1, 0.35, 0.3 }

local LOOT_ITEM = (Enum and Enum.LootSlotType and Enum.LootSlotType.Item) or 1
local REAGENT_BAG = Enum and Enum.BagIndex and Enum.BagIndex.ReagentBag or nil
local CLASS_CONTAINER, CLASS_QUIVER = 1, 11
local AUTO_FREE = 2           -- a merchant opening with this many general slots free or fewer shows Make room

local GROUP_TEXT = { "Marked Toss", "Junk", "No use found", "Has a use", "Kept" }
local GROUP_WHY = {
  "you marked it Toss",
  "it is junk (grey, or nothing uses it and a merchant buys it)",
  "nothing in your quests, recipes or gear uses it",
  "it has a use, but less than the rest",
  "you marked it Keep",
}

-- Windows in which using a bag item means something other than selling it.
local BLOCKING = {
  { "mail", "the mailbox" }, { "trade", "the trade window" }, { "bank", "the bank" },
  { "auction", "the auction house" },
}

---------------------------------------------------------------------------------------------------
-- Small helpers
---------------------------------------------------------------------------------------------------

-- A setting of this file's windows; every window needs UI.lua's widgets, so all are off without it.
local function On(key)
  if not ns.UI then return false end
  if type(ns.Setting) ~= "function" then return true end
  local ok, v = pcall(ns.Setting, key)
  return not ok or v ~= false
end

local function InCombat()
  return InCombatLockdown and InCombatLockdown() and true or false
end

local function CursorBusy()
  if CursorHasItem and CursorHasItem() then return true end
  if GetCursorInfo and GetCursorInfo() ~= nil then return true end
  return false
end

local function Colour(fs, c)
  fs:SetTextColor(c[1], c[2], c[3])
end

local function QualityColour(q)
  if q and C_Item and C_Item.GetItemQualityColor then
    local ok, r, g, b = pcall(C_Item.GetItemQualityColor, q)
    if ok and r then return r, g, b end
  end
  return 1, 1, 1
end

local function Shares(a, b)
  if a <= 0 or b <= 0 then return false end
  if bit and bit.band then return bit.band(a, b) ~= 0 end
  while a > 0 and b > 0 do
    if a % 2 == 1 and b % 2 == 1 then return true end
    a, b = floor(a / 2), floor(b / 2)
  end
  return false
end

-- Facts about an item: name, quality, max stack, vendor price, class, crafting reagent flag, family.
local factCache = {}
local function Facts(id)
  local f = factCache[id]
  if f then return f end
  f = { stack = 1, family = 0 }
  local info = (C_Item and C_Item.GetItemInfo) or GetItemInfo
  local cached = false
  if info then
    local ok, name, _, quality, _, _, _, _, stack, _, icon, sell, classID, _, _, _, _, reagent = pcall(info, id)
    if ok and ns.str(name) then
      cached = true
      f.name, f.quality, f.icon = name, ns.num(quality), icon
      f.stack = ns.num(stack) or 1
      f.sell = ns.num(sell)
      f.class = ns.num(classID)
      f.reagent = reagent == true
    end
  end
  if not f.class then
    local instant = (C_Item and C_Item.GetItemInfoInstant) or GetItemInfoInstant
    if instant then
      local ok, _, _, _, _, icon, classID = pcall(instant, id)
      if ok then
        f.class = ns.num(classID)
        f.icon = f.icon or icon
      end
    end
  end
  local family = (C_Item and C_Item.GetItemFamily) or GetItemFamily
  if family then
    local ok, fam = pcall(family, id)
    f.family = ok and ns.num(fam) or 0
  end
  if cached then factCache[id] = f end
  return f
end

local function LinkName(link)
  return type(link) == "string" and ns.str(link:match("|h%[(.-)%]|h")) or nil
end

-- "3 x [Linen Cloth]" (or the bare name for one).
local function Named(e)
  local name = e.link or e.name or ("item " .. tostring(e.id))
  if (e.count or 1) > 1 then return e.count .. " x " .. name end
  return name
end

---------------------------------------------------------------------------------------------------
-- Bags
---------------------------------------------------------------------------------------------------

local function BagIds()
  local ids = {}
  local first = BACKPACK_CONTAINER or 0
  local last = NUM_TOTAL_EQUIPPED_BAG_SLOTS or NUM_BAG_SLOTS or 4
  for bag = first, last do ids[#ids + 1] = bag end
  return ids
end

local function NumSlots(bag)
  local fn = C_Container and C_Container.GetContainerNumSlots
  if not fn then return 0 end
  local ok, n = pcall(fn, bag)
  return (ok and ns.num(n)) or 0
end

-- free slots, family (0 = takes anything)
local function BagFree(bag)
  local fn = C_Container and C_Container.GetContainerNumFreeSlots
  if not fn then return 0, 0 end
  local ok, free, family = pcall(fn, bag)
  if not ok then return 0, 0 end
  return ns.num(free) or 0, ns.num(family) or 0
end

local function BagKind(bag)
  if REAGENT_BAG ~= nil and bag == REAGENT_BAG then return "reagent", 0 end
  local _, family = BagFree(bag)
  if family ~= 0 then return "special", family end
  return "general", 0
end

local function BagName(bag)
  local fn = (C_Container and C_Container.GetBagName) or GetBagName
  if fn then
    local ok, name = pcall(fn, bag)
    if ok and ns.str(name) then return name end
  end
  return "bag " .. tostring(bag)
end

-- Whether a slot in a bag of this kind can hold the item.
local function Takes(kind, family, id)
  if kind == "general" then return true end
  local f = Facts(id)
  if kind == "reagent" then return f.reagent == true end
  if f.class == CLASS_CONTAINER or f.class == CLASS_QUIVER then return false end
  return Shares(f.family or 0, family or 0)
end

local function GeneralFree()
  local n = 0
  for _, bag in ipairs(BagIds()) do
    if BagKind(bag) == "general" then n = n + (BagFree(bag)) end
  end
  return n
end

local function IsQuestItem(bag, slot)
  local fn = C_Container and C_Container.GetContainerItemQuestInfo
  if not fn then return false end
  local ok, q = pcall(fn, bag, slot)
  if not ok or type(q) ~= "table" then return false end
  return q.isQuestItem == true or (ns.num(q.questID) or 0) > 0
end

-- Everything in the bags: stacks { bag, slot, id, link, name, icon, count, quality, locked, kind, family }
-- and empty slots { bag, slot, kind, family }.
local function ScanBags()
  local stacks, empty = {}, {}
  for _, bag in ipairs(BagIds()) do
    local kind, family = BagKind(bag)
    for slot = 1, NumSlots(bag) do
      local info = ns.ContainerInfo and ns.ContainerInfo(bag, slot)
      local id = info and ns.num(info.itemID)
      if id then
        local link = ns.str(info.hyperlink)
        stacks[#stacks + 1] = {
          bag = bag, slot = slot, id = id, link = link,
          name = LinkName(link) or ns.str(info.itemName) or Facts(id).name,
          icon = info.iconFileID, count = ns.num(info.stackCount) or 1,
          quality = ns.num(info.quality), locked = info.isLocked == true,
          kind = kind, family = family,
        }
      elseif not info then
        empty[#empty + 1] = { bag = bag, slot = slot, kind = kind, family = family }
      end
    end
  end
  return stacks, empty
end

-- The slot still holds what e describes, unlocked.
local function StillThere(e)
  local info = ns.ContainerInfo and ns.ContainerInfo(e.bag, e.slot)
  if not info or ns.num(info.itemID) ~= e.id or info.isLocked then return false end
  return (ns.num(info.stackCount) or 1) == (e.count or 1)
end

---------------------------------------------------------------------------------------------------
-- Verdicts and the "least useful" order
---------------------------------------------------------------------------------------------------

local verdictFailed = false

local function VerdictOf(id, link)
  if not ns.Verdict then return nil end
  local ok, v = pcall(ns.Verdict, id, link)
  if not ok then
    if not verdictFailed then
      verdictFailed = true
      ns.LogError("rooms:verdict", v)
    end
    return nil
  end
  return type(v) == "table" and v or nil
end

-- A quest reason to keep it: in your log, still open to you, or open from a later level (Verdict.lua).
local function QuestWants(v)
  if type(v.reasons) ~= "table" then return false end
  for _, r in ipairs(v.reasons) do
    if type(r) == "table" and r.kind == "quest" and r.keep then return true end
  end
  return false
end

-- Group 1-4 for a stack that may be offered, or nil and why not.
local function Classify(e)
  local v = VerdictOf(e.id, e.link)
  if not v then return nil, nil, "Ironvault can't judge this item yet." end
  if v.mark == "keep" then return nil, v, "You marked it Keep." end
  if IsQuestItem(e.bag, e.slot) then return nil, v, "It is a quest item." end
  if v.mark == "toss" then return 1, v end
  if v.keep == nil then return nil, v, "Ironvault can't judge this item yet." end
  if QuestWants(v) then return nil, v, "A quest wants it." end
  if v.junk then return 2, v end
  if v.keep == false then return 3, v end
  return 4, v
end

-- Whole-stack value and where it comes from ("Auction" | "Disenchant" | "Vendor"): per item ns.BestWay's
-- value (vendor, AH net or disenchant), else the vendor price.
local function StackValue(e)
  local per, way
  if ns.BestWay then
    local ok, best, value = pcall(ns.BestWay, e.id, e.link)
    if ok and type(value) == "number" and value > 0 then per, way = value, best end
  end
  if not per and ns.VendorSellPrice then per, way = ns.VendorSellPrice(e.id), "Vendor" end
  if not per then return nil end
  return per * (e.count or 1), way
end

local function FirstReason(v)
  if type(v) ~= "table" or type(v.reasons) ~= "table" then return nil end
  local r = v.reasons[1]
  return type(r) == "table" and ns.str(r.text) or nil
end

-- Every stack that may be offered, least useful first.
local function Candidates(stacks)
  local out = {}
  for _, e in ipairs(stacks) do
    local group, v = Classify(e)
    if group then
      e.group, e.verdict = group, v
      e.value, e.best = StackValue(e)
      e.vendor = ns.VendorSellPrice and ns.VendorSellPrice(e.id) or nil
      out[#out + 1] = e
    end
  end
  table.sort(out, function(a, b)
    if a.group ~= b.group then return a.group < b.group end
    if (a.value ~= nil) ~= (b.value ~= nil) then return a.value ~= nil end
    if a.value and a.value ~= b.value then return a.value < b.value end
    if a.name ~= b.name then return tostring(a.name) < tostring(b.name) end
    if a.bag ~= b.bag then return a.bag < b.bag end
    return a.slot < b.slot
  end)
  return out
end

local function WhyText(e)
  local why = GROUP_WHY[e.group] or "?"
  local first = FirstReason(e.verdict)
  if first and e.group ~= 3 and e.group ~= 5 then why = why .. " (" .. first .. ")" end
  return why
end

local function ValueText(e)
  if e.value then return ns.Money(e.value) end
  return "?"
end

---------------------------------------------------------------------------------------------------
-- The acting functions. Each is called only from one button's click handler (see SAFETY).
---------------------------------------------------------------------------------------------------

local function MerchantOpen()
  if not (ns.IsOpen and ns.IsOpen("merchant")) then return false end
  if MerchantFrame and MerchantFrame.IsShown and not MerchantFrame:IsShown() then return false end
  return true
end

local function SellBlocked()
  if not MerchantOpen() then return "Sell works only while a merchant is open." end
  for _, b in ipairs(BLOCKING) do
    if ns.IsOpen and ns.IsOpen(b[1]) then return "Close " .. b[2] .. " first." end
  end
  return nil
end

-- Sell one stack to the open merchant. Returns true, or false and why not.
local function SellStack(e)
  if InCombat() then return false, "In combat: nothing is sold until combat ends." end
  local blocked = SellBlocked()
  if blocked then return false, blocked end
  if CursorBusy() then return false, "Put down what is on your cursor first." end
  if not (e.vendor and e.vendor > 0) then return false, "A merchant doesn't buy " .. Named(e) .. "." end
  if not StillThere(e) then return false, "Your bags changed: the list is updated." end
  local group, _, why = Classify(e)
  if not group then return false, why end
  -- Checked again right before the call: without a merchant this would USE the item.
  if not MerchantOpen() then return false, "Sell works only while a merchant is open." end
  C_Container.UseContainerItem(e.bag, e.slot)
  return true
end

-- Move one whole stack: pick it up, put it down in `to` (an empty slot, or a part stack of the same item
-- with room for all of it). Returns true, or false and why not.
local function MoveStack(from, to)
  if InCombat() then return false, "In combat: nothing is moved until combat ends." end
  if CursorBusy() then return false, "Put down what is on your cursor first." end
  if not StillThere(from) then return false, "Your bags changed: look again." end
  local target = ns.ContainerInfo and ns.ContainerInfo(to.bag, to.slot)
  local targetID = target and ns.num(target.itemID)
  if to.id then
    if targetID ~= to.id or target.isLocked then return false, "Your bags changed: look again." end
    if (ns.num(target.stackCount) or 1) + from.count > Facts(from.id).stack then
      return false, "That stack has no room for all of it any more."
    end
  elseif target then
    return false, "That slot isn't empty any more."
  end
  C_Container.PickupContainerItem(from.bag, from.slot)
  local kind, cursorID = GetCursorInfo()
  if kind ~= "item" or ns.num(cursorID) ~= from.id then
    ClearCursor()
    return false, "The game didn't pick it up; nothing moved."
  end
  C_Container.PickupContainerItem(to.bag, to.slot)
  if CursorHasItem and CursorHasItem() then
    ClearCursor()
    return false, "The game didn't take the move; the stack went back."
  end
  return true
end

-- Whether e may be deleted now: true, or false and why not.
local function CanDelete(e)
  if not e then return false, "Nothing chosen." end
  if InCombat() then return false, "In combat: nothing is deleted until combat ends." end
  if not StillThere(e) then return false, "Your bags changed: the list is updated." end
  local group, _, why = Classify(e)
  if not group then return false, why end
  return true
end

local pending          -- the stack the open delete dialog names (set by the Delete click)
local dialogs = {}     -- the two delete dialogs (Make room, Loot room); at most one is shown at a time
local SayIn            -- forward: SayIn(where, text, colour)
local RefreshAll       -- forward

-- The accept handler of the delete dialog: the second, confirming click. The ONLY place that deletes.
local function ConfirmDelete()
  local e = pending
  pending = nil
  if not e then return end
  local ok, why = CanDelete(e)
  if not ok then
    SayIn(e.where, why, GOLD)
    return
  end
  if CursorBusy() then
    SayIn(e.where, "Put down what is on your cursor first.", GOLD)
    return
  end
  C_Container.PickupContainerItem(e.bag, e.slot)
  local kind, cursorID = GetCursorInfo()
  if kind ~= "item" or ns.num(cursorID) ~= e.id then
    ClearCursor()
    SayIn(e.where, "The game didn't pick it up; nothing was deleted.", GOLD)
    return
  end
  DeleteCursorItem()
  SayIn(e.where, "Deleted " .. Named(e) .. ".", GOOD)
end

local function CancelDelete()
  pending = nil
end

local function DeleteText(e)
  local worth = e.value and ("Worth about " .. ns.Money(e.value) .. " (assumed from prices)") or "Value unknown"
  if e.vendor and e.vendor > 0 then
    worth = worth .. "; a merchant pays " .. ns.Money(e.vendor * (e.count or 1)) .. "."
  else
    worth = worth .. "."
  end
  return "Delete " .. Named(e) .. "?\n\nSuggested because " .. WhyText(e) .. ".\n" .. worth
    .. "\n\nThis can't be undone."
end

-- The first click: opens the dialog. Deleting takes the dialog's Delete click (ConfirmDelete).
local function AskDelete(e, where, dialog)
  local ok, why = CanDelete(e)
  if not ok then
    SayIn(where, why, GOLD)
    return
  end
  -- One question at a time: another open delete dialog is closed, so the dialog that confirms is
  -- always the one that names `pending`.
  for _, d in ipairs(dialogs) do
    if d ~= dialog and d:IsShown() then d:Hide() end
  end
  pending = e
  e.where = where
  dialog:Show(DeleteText(e), "Delete", ConfirmDelete, "Keep it", CancelDelete)
end

local function SetMarkFor(e, mark, where)
  if type(ns.SetMark) ~= "function" then
    SayIn(where, "Marks aren't available (Verdict.lua isn't loaded).", GOLD)
    return
  end
  ns.SetMark(e.id, mark)   -- Verdict.lua tells BagMarks.lua (ns.OnVerdictsChanged)
  local name = e.link or e.name or ("item " .. e.id)
  if mark == "keep" then
    SayIn(where, name .. " is marked Keep: it's under Kept at the bottom of the list.", GOOD)
  elseif mark == "toss" then
    SayIn(where, name .. " is marked Toss.", GOOD)
  else
    SayIn(where, name .. ": mark removed.", GOOD)
  end
  RefreshAll()
end

---------------------------------------------------------------------------------------------------
-- Make room window
---------------------------------------------------------------------------------------------------

local WIDTH, HEIGHT = 500, 446
local ROW_H, ROWS = 24, 13
local BAR_W = 10
local NAME_W = 190            -- the name and its count
local MENU_W, MENU_ITEM_H = 190, 20
local USED_GROUP = 4          -- "Has a use": starts folded, so useful items aren't beside a Sell button
local KEPT_GROUP = 5          -- your Keep marks: shown so a mark can be removed, never sold or deleted

local SORTS = {
  { value = "useful", text = "Least useful first" },
  { value = "low", text = "Lowest value first" },
  { value = "high", text = "Highest value first" },
  { value = "name", text = "Name" },
}
local VALUE_TAG = { Auction = "auction", Disenchant = "disenchant" }   -- worth more there than at a merchant

local win, slots, bar, statusText, emptyText, freeText, sortChoice, rowMenu, roomDialog
local entries = {}            -- the stacks on offer, least useful first (Candidates)
local kept = {}               -- the stacks you marked Keep, by name (KeptStacks); never in entries
local lines = {}              -- what the list shows: { group =, count = } headings and { entry = } rows
local folded = {}             -- [group] = true; starts afresh each time the window opens
local offset = 0
local autoOpened = false
local settingBar = false

local function SetStatus(text, colour)
  if not statusText then return end
  Colour(statusText, colour or GREY)
  statusText:SetText(text or "")
end

local function RoomState()
  local db = ns.db
  if type(db) ~= "table" then return {} end
  if type(db.ui) ~= "table" then db.ui = {} end
  if type(db.ui.room) ~= "table" then db.ui.room = {} end
  return db.ui.room
end

-- The remembered order: one of SORTS, else "useful".
local function SortKey()
  local key = RoomState().sort
  for _, s in ipairs(SORTS) do
    if s.value == key then return key end
  end
  return "useful"
end

local function SavePos()
  local point, _, relPoint, x, y = win:GetPoint(1)
  if point then RoomState().pos = { point = point, rel = relPoint, x = floor(x + 0.5), y = floor(y + 0.5) } end
end

local function PlaceWindow()
  local p = RoomState().pos
  win:ClearAllPoints()
  if type(p) == "table" and type(p.point) == "string" and tonumber(p.x) and tonumber(p.y) then
    win:SetPoint(p.point, UIParent, p.rel or p.point, p.x, p.y)
  elseif MerchantFrame and MerchantFrame.IsShown and MerchantFrame:IsShown() then
    win:SetPoint("TOPLEFT", MerchantFrame, "TOPRIGHT", 8, 0)
  else
    win:SetPoint("CENTER", UIParent, "CENTER", 0, 60)
  end
end

-- The stacks in the bags with your own Keep mark, by name.
local function KeptStacks(stacks)
  local out = {}
  if type(ns.GetMark) ~= "function" then return out end
  for _, e in ipairs(stacks) do
    if ns.GetMark(e.id) == "keep" then
      e.group, e.verdict = KEPT_GROUP, VerdictOf(e.id, e.link)
      e.value, e.best = StackValue(e)
      out[#out + 1] = e
    end
  end
  table.sort(out, function(a, b)
    if a.name ~= b.name then return tostring(a.name) < tostring(b.name) end
    if a.bag ~= b.bag then return a.bag < b.bag end
    return a.slot < b.slot
  end)
  return out
end

-- The stacks on offer: groups under headings, or one plain list in the chosen order.
local function BuildOffered()
  local key = SortKey()
  if key == "useful" then
    local counts = {}
    for _, e in ipairs(entries) do counts[e.group] = (counts[e.group] or 0) + 1 end
    local last
    for _, e in ipairs(entries) do
      if e.group ~= last then
        last = e.group
        lines[#lines + 1] = { group = last, count = counts[last] }
      end
      if not folded[last] then lines[#lines + 1] = { entry = e } end
    end
    return
  end
  for i, e in ipairs(entries) do lines[i] = { entry = e, rank = i } end   -- rank: ties stay in "useful" order
  table.sort(lines, function(a, b)
    local x, y = a.entry, b.entry
    if key == "name" then
      local n, m = tostring(x.name):lower(), tostring(y.name):lower()
      if n ~= m then return n < m end
    else
      if (x.value ~= nil) ~= (y.value ~= nil) then return x.value ~= nil end   -- unknown values last
      if x.value and x.value ~= y.value then
        if key == "low" then return x.value < y.value end
        return x.value > y.value
      end
    end
    return a.rank < b.rank
  end)
end

-- Builds `lines`: the stacks on offer, then the Kept group whatever the order.
local function BuildLines()
  lines = {}
  BuildOffered()
  if #kept == 0 then return end
  lines[#lines + 1] = { group = KEPT_GROUP, count = #kept }
  if folded[KEPT_GROUP] then return end
  for _, e in ipairs(kept) do lines[#lines + 1] = { entry = e } end
end

-- The row's one button: Unmark for a Kept row, Sell when the open merchant buys the item, otherwise Delete.
-- r.act is what the button says, and the click does exactly that (never a sale from a button that says Delete).
local function RowButton(r, e)
  local ready = not InCombat() and not e.locked
  if e.group == KEPT_GROUP then
    r.act = "unmark"
    r.main:SetNormalFontObject("GameFontHighlightSmall")
    r.main:SetText("Unmark")
    r.main:SetEnabled(true)   -- changes only your mark, so in combat too
  elseif MerchantOpen() and (e.vendor or 0) > 0 then
    r.act = "sell"
    r.main:SetNormalFontObject("GameFontNormalSmall")
    r.main:SetText("Sell")
    r.main:SetEnabled(ready and SellBlocked() == nil)
  else
    r.act = "delete"
    r.main:SetNormalFontObject("GameFontHighlightSmall")
    r.main:SetText("Delete")
    r.main:SetEnabled(ready)
  end
end

local function ShowEntry(r, e)
  r.icon:SetTexture(e.icon or Facts(e.id).icon)
  r.count:SetText((e.count or 1) > 1 and ("x" .. e.count) or "")
  r.name:SetWidth(0)   -- its natural width, then cut so the count always fits behind it
  r.name:SetText(e.name or ("item " .. e.id))
  r.name:SetTextColor(QualityColour(e.quality))
  r.name:SetWidth(min((r.name:GetStringWidth() or 0) + 2, NAME_W - (r.count:GetStringWidth() or 0) - 6))
  r.value:SetText(ValueText(e))
  r.tag:SetText(VALUE_TAG[e.best or ""] or "")
  RowButton(r, e)
end

local function ShowFree()
  local n = GeneralFree()
  local text = n .. (n == 1 and " bag slot free." or " bag slots free.")
  if InCombat() then
    text = text .. " Wait until combat ends."
  elseif not MerchantOpen() then
    text = text .. " Open a merchant to sell."
  else
    local blocked = SellBlocked()
    if blocked then text = text .. " " .. blocked end
  end
  freeText:SetText(text)
end

local function ShowRows()
  if not slots then return end
  local n = #lines
  local most = max(0, n - ROWS)
  offset = max(0, min(offset, most))
  for i = 1, ROWS do
    local r, h = slots[i].row, slots[i].head
    local line = lines[offset + i]
    r.data = line and line.entry or nil
    h.group = line and line.group or nil
    if r.data then ShowEntry(r, r.data) end
    if h.group then
      h.text:SetText((GROUP_TEXT[h.group] or "?") .. " (" .. line.count .. ")")
      h.sign:SetTexture(folded[h.group] and "Interface\\Buttons\\UI-PlusButton-Up"
        or "Interface\\Buttons\\UI-MinusButton-Up")
    end
    r:SetShown(r.data ~= nil)
    h:SetShown(h.group ~= nil)
  end
  emptyText:SetShown(n == 0)
  settingBar = true
  bar:SetMinMaxValues(0, most)
  bar:SetValue(offset)
  settingBar = false
  bar:SetShown(most > 0)
  ShowFree()
end

local function RefreshRoom()
  if not win or not win:IsShown() then return end
  local stacks = ScanBags()
  entries = Candidates(stacks)
  kept = KeptStacks(stacks)
  if not ns.Verdict then
    emptyText:SetText("Ironvault's verdict isn't loaded, so nothing can be judged.")
  else
    emptyText:SetText("Nothing to offer: everything left is kept, a quest item, or not judged yet.")
  end
  BuildLines()
  ShowRows()
end

-- The right-click menu of one row. Its choices set your mark or open the delete dialog; none of them
-- sells, moves or deletes anything itself.
local function BuildRowMenu()
  local UI = ns.UI
  local menu = { items = {} }
  local cover = CreateFrame("Button", nil, win)   -- a click anywhere else in the window closes the menu
  cover:SetAllPoints(win)
  cover:SetFrameLevel(win:GetFrameLevel() + 40)
  cover:RegisterForClicks("LeftButtonUp", "RightButtonUp")
  cover:SetScript("OnClick", function() cover:Hide() end)
  cover:EnableMouseWheel(true)
  cover:SetScript("OnMouseWheel", function() cover:Hide() end)
  cover:Hide()
  local box = UI.Panel(cover)
  box:SetFrameStrata("FULLSCREEN_DIALOG")
  box:SetClampedToScreen(true)
  box:EnableMouse(true)
  if box.SetBackdropColor then box:SetBackdropColor(0.05, 0.05, 0.05, 0.97) end

  local function Item(i, onClick)
    local it = CreateFrame("Button", nil, box)
    it:SetHeight(MENU_ITEM_H)
    it:SetPoint("TOPLEFT", box, "TOPLEFT", 6, -6 - (i - 1) * MENU_ITEM_H)
    it:SetPoint("RIGHT", box, "RIGHT", -6, 0)
    local hl = it:CreateTexture(nil, "HIGHLIGHT")
    hl:SetAllPoints()
    hl:SetColorTexture(1, 1, 1, 0.15)
    it.text = UI.Text(it, "small")
    it.text:SetPoint("LEFT", it, "LEFT", 4, 0)
    it:SetScript("OnClick", function()
      local e = menu.entry
      cover:Hide()
      if e then ns.Safe("room:menu", onClick, e) end
    end)
    menu.items[i] = it
  end
  Item(1, function(e) SetMarkFor(e, e.group ~= KEPT_GROUP and "keep" or nil, "room") end)
  Item(2, function(e)
    local marked = e.verdict and e.verdict.mark == "toss"
    SetMarkFor(e, (not marked) and "toss" or nil, "room")
  end)
  Item(3, function(e) AskDelete(e, "room", roomDialog) end)
  menu.items[3].text:SetText("Delete...")

  function menu:Open(e)
    self.entry = e
    local marked = e.verdict and e.verdict.mark == "toss"
    local isKept = e.group == KEPT_GROUP
    self.items[1].text:SetText(isKept and "Remove the Keep mark" or "Keep: don't offer it again")
    self.items[3]:SetShown(not isKept)   -- a kept item can't be deleted
    box:SetSize(MENU_W, (isKept and 2 or 3) * MENU_ITEM_H + 12)
    self.items[2].text:SetText(marked and "Remove the Toss mark" or "Toss: move it to the top")
    local x, y = GetCursorPosition()
    local scale = box:GetEffectiveScale()
    box:ClearAllPoints()
    box:SetPoint("TOPLEFT", UIParent, "BOTTOMLEFT", x / scale, y / scale)
    cover:Show()
  end

  function menu:Hide()
    self.entry = nil
    cover:Hide()
  end
  return menu
end

local function PlaceSlot(f, parent, i)
  f:SetHeight(ROW_H)
  f:SetPoint("TOPLEFT", parent, "TOPLEFT", 0, -(i - 1) * ROW_H)
  f:SetPoint("RIGHT", parent, "RIGHT", -(BAR_W + 4), 0)
  local hl = f:CreateTexture(nil, "HIGHLIGHT")
  hl:SetAllPoints()
  hl:SetColorTexture(1, 1, 1, 0.08)
  f:Hide()
end

-- A group's heading: a click folds or unfolds the group.
local function MakeHeading(parent, i)
  local h = CreateFrame("Button", nil, parent)
  PlaceSlot(h, parent, i)
  local back = h:CreateTexture(nil, "BACKGROUND")
  back:SetPoint("TOPLEFT", h, "TOPLEFT", 0, -2)
  back:SetPoint("BOTTOMRIGHT", h, "BOTTOMRIGHT", 0, 1)
  back:SetColorTexture(1, 1, 1, 0.07)
  h.sign = h:CreateTexture(nil, "ARTWORK")
  h.sign:SetSize(14, 14)
  h.sign:SetPoint("LEFT", h, "LEFT", 6, 0)
  h.text = ns.UI.Text(h, "small", GOLD)
  h.text:SetPoint("LEFT", h, "LEFT", 28, 0)
  h:SetScript("OnClick", function(self)
    ns.Safe("room:fold", function()
      if not self.group then return end
      folded[self.group] = not folded[self.group]
      BuildLines()
      ShowRows()
    end)
  end)
  return h
end

local function MakeRow(parent, i)
  local UI = ns.UI
  local r = CreateFrame("Button", nil, parent)
  PlaceSlot(r, parent, i)
  r.icon = r:CreateTexture(nil, "ARTWORK")
  r.icon:SetSize(ROW_H - 4, ROW_H - 4)
  r.icon:SetPoint("LEFT", r, "LEFT", 3, 0)
  r.name = UI.Text(r, "small")
  r.name:SetPoint("LEFT", r, "LEFT", 28, 0)
  r.name:SetWordWrap(false)
  r.count = UI.Text(r, "small", GREY)
  r.count:SetPoint("LEFT", r.name, "RIGHT", 4, 0)

  r.main = UI.Button(r, "Sell", 62, function()
    local e = r.data
    if not e then return end
    if r.act == "sell" then
      local ok, why = SellStack(e)
      if ok then SetStatus("Sold " .. Named(e) .. ".", GOOD) else SetStatus(why, GOLD) end
    elseif r.act == "unmark" then
      SetMarkFor(e, nil, "room")
    elseif r.act == "delete" then
      AskDelete(e, "room", roomDialog)
    end
  end)
  r.main:SetPoint("RIGHT", r, "RIGHT", -2, 0)
  r.tag = UI.Text(r, "small", GREY)
  r.tag:SetPoint("RIGHT", r.main, "LEFT", -6, 0)
  r.tag:SetWidth(60)
  r.tag:SetWordWrap(false)
  r.value = UI.Text(r, "small")
  r.value:SetPoint("RIGHT", r.tag, "LEFT", -6, 0)
  r.value:SetWidth(96)
  r.value:SetJustifyH("RIGHT")
  r.value:SetWordWrap(false)

  r:RegisterForClicks("RightButtonUp")
  r:SetScript("OnClick", function(self)
    ns.Safe("room:rightclick", function()
      if not self.data then return end
      GameTooltip:Hide()
      rowMenu:Open(self.data)
    end)
  end)
  r:SetScript("OnEnter", function(self)
    local e = self.data
    if not e then return end
    GameTooltip:SetOwner(self, "ANCHOR_RIGHT")
    if pcall(GameTooltip.SetBagItem, GameTooltip, e.bag, e.slot) then
      GameTooltip:AddLine("Ironvault: " .. WhyText(e) .. ".", GREY[1], GREY[2], GREY[3], true)
      GameTooltip:Show()
    else
      GameTooltip:Hide()
    end
  end)
  r:SetScript("OnLeave", function(self)
    if GameTooltip:GetOwner() == self then GameTooltip:Hide() end
  end)
  return r
end

local function MakeBar(area)
  local b = CreateFrame("Slider", nil, area)
  b:SetOrientation("VERTICAL")
  b:SetPoint("TOPRIGHT", area, "TOPRIGHT", 0, 0)
  b:SetPoint("BOTTOMRIGHT", area, "BOTTOMRIGHT", 0, 0)
  b:SetWidth(BAR_W)
  local track = b:CreateTexture(nil, "BACKGROUND")
  track:SetAllPoints()
  track:SetColorTexture(0, 0, 0, 0.35)
  b:SetThumbTexture("Interface\\Buttons\\UI-ScrollBar-Knob")
  local thumb = b:GetThumbTexture()
  if thumb then thumb:SetSize(BAR_W + 6, 22) end
  b:SetMinMaxValues(0, 0)
  b:SetValueStep(1)
  if b.SetObeyStepOnDrag then b:SetObeyStepOnDrag(true) end
  b:SetValue(0)
  b:SetScript("OnValueChanged", function(_, value)
    if settingBar then return end
    local v = floor(value + 0.5)
    if v ~= offset then
      offset = v
      ShowRows()
    end
  end)
  return b
end

local function BuildRoom()
  local UI = ns.UI
  win = UI.Panel(UIParent)
  win:SetSize(WIDTH, HEIGHT)
  win:SetFrameStrata("DIALOG")
  win:SetClampedToScreen(true)
  win:SetMovable(true)
  win:EnableMouse(true)
  win:RegisterForDrag("LeftButton")
  win:SetScript("OnDragStart", function(self) self:StartMoving() end)
  win:SetScript("OnDragStop", function(self)
    self:StopMovingOrSizing()
    ns.Safe("room:savepos", SavePos)
  end)
  win:Hide()

  local title = UI.Text(win, "large")
  title:SetPoint("TOPLEFT", win, "TOPLEFT", 14, -12)
  title:SetText("Ironvault: Make room")

  local close = CreateFrame("Button", nil, win, "UIPanelCloseButton")
  close:SetPoint("TOPRIGHT", win, "TOPRIGHT", -2, -2)
  close:SetScript("OnClick", function() win:Hide() end)

  sortChoice = UI.Choice(win, SORTS, function(v)
    RoomState().sort = v
    offset = 0
    BuildLines()
    ShowRows()
  end)
  sortChoice.frame:SetWidth(160)
  sortChoice.frame:SetPoint("TOPRIGHT", win, "TOPRIGHT", -14, -36)
  local sortLabel = UI.Text(win, "small", GREY)
  sortLabel:SetPoint("RIGHT", sortChoice.frame, "LEFT", -6, 0)
  sortLabel:SetText("Sort")

  freeText = UI.Text(win, "small")
  freeText:SetPoint("TOPLEFT", win, "TOPLEFT", 14, -41)
  freeText:SetPoint("RIGHT", sortLabel, "LEFT", -8, 0)
  freeText:SetWordWrap(false)

  local area = CreateFrame("Frame", nil, win)
  area:SetPoint("TOPLEFT", win, "TOPLEFT", 12, -64)
  area:SetPoint("TOPRIGHT", win, "TOPRIGHT", -12, -64)
  area:SetHeight(ROWS * ROW_H)
  area:EnableMouseWheel(true)
  area:SetScript("OnMouseWheel", function(_, delta)
    offset = offset - delta * 3
    ShowRows()
  end)
  bar = MakeBar(area)
  local made = {}
  for i = 1, ROWS do made[i] = { row = MakeRow(area, i), head = MakeHeading(area, i) } end
  slots = made

  emptyText = UI.Text(area, "normal", GREY)
  emptyText:SetPoint("TOP", area, "TOP", 0, -20)
  emptyText:SetWidth(WIDTH - 80)
  emptyText:SetJustifyH("CENTER")
  emptyText:Hide()

  statusText = UI.Text(win, "small", GREY)
  statusText:SetPoint("BOTTOMLEFT", win, "BOTTOMLEFT", 14, 42)
  statusText:SetWidth(WIDTH - 28)
  statusText:SetWordWrap(true)

  local hint = UI.Text(win, "small", GREY)
  hint:SetPoint("BOTTOMLEFT", win, "BOTTOMLEFT", 14, 25)
  hint:SetText("Right-click an item to keep, toss or delete it.")
  local credit = UI.Text(win, "small", GREY)
  credit:SetPoint("BOTTOMLEFT", win, "BOTTOMLEFT", 14, 11)
  credit:SetText("Values are assumed, from Blizzard auction prices or what a merchant pays.")

  rowMenu = BuildRowMenu()
  roomDialog = UI.Dialog(win, "Delete")
  dialogs[#dialogs + 1] = roomDialog

  win:SetScript("OnShow", function()
    ns.Safe("room:show", function()
      SetStatus("")
      folded = { [USED_GROUP] = true, [KEPT_GROUP] = true }
      offset = 0
      sortChoice:SetValue(SortKey())
      RefreshRoom()
    end)
  end)
  win:SetScript("OnHide", function()
    autoOpened = false
    rowMenu:Hide()
    if pending and pending.where == "room" then pending = nil end
  end)
end

-- Opens the Make room window (slash command, settings button, or a merchant with full bags).
function ns.OpenMakeRoom(auto)
  if not On("make_room") then return false end
  if not win then BuildRoom() end
  if win:IsShown() then
    RefreshRoom()
    return true
  end
  autoOpened = auto and true or false
  PlaceWindow()
  win:Show()
  autoOpened = auto and true or false   -- OnHide of an earlier showing doesn't undo it
  return true
end

function ns.CloseMakeRoom()
  if win and win:IsShown() then win:Hide() end
end

function ns.ToggleMakeRoom()
  if win and win:IsShown() then
    ns.CloseMakeRoom()
  elseif not ns.OpenMakeRoom() then
    if ns.OpenSettings then ns.OpenSettings() end   -- switched off: show where to switch it on
  end
end

---------------------------------------------------------------------------------------------------
-- Loot room card
---------------------------------------------------------------------------------------------------

local CARD_W, CARD_H = 420, 260

local card, cardItem, cardIcon, cardStatus, lootDialog
local optRows = {}
local takeBtn, roomBtn
local target          -- the loot slot that won't fit { slot, link, id, count, name, icon, quality }
local options = {}    -- { combine =, move =, delete = }
local dismissed = false

local function SetCardStatus(text, colour)
  if not cardStatus then return end
  Colour(cardStatus, colour or GREY)
  cardStatus:SetText(text or "")
end

-- Loot items in the window: { slot, link, id, count, name, icon, quality }
local function LootItems()
  local out = {}
  local n = GetNumLootItems and GetNumLootItems() or 0
  for slot = 1, n do
    local isItem = true
    if GetLootSlotType then isItem = GetLootSlotType(slot) == LOOT_ITEM end
    if isItem and (not LootSlotHasItem or LootSlotHasItem(slot)) then
      local link = GetLootSlotLink and ns.str(GetLootSlotLink(slot))
      local id = ns.LinkItemID(link)
      if id then
        local icon, name, count, _, quality = GetLootSlotInfo(slot)
        out[#out + 1] = {
          slot = slot, link = link, id = id, count = ns.num(count) or 1,
          name = ns.str(name) or LinkName(link), icon = icon, quality = ns.num(quality),
        }
      end
    end
  end
  return out
end

-- A placer over the bags as they are: place(id, count) -> true when it fits (and books the room).
local function Placer(stacks, empty)
  local room = {}
  for _, s in ipairs(stacks) do
    local most = Facts(s.id).stack
    if most > 1 and s.count < most and not s.locked then
      room[s.id] = (room[s.id] or 0) + (most - s.count)
    end
  end
  local free = {}
  for i, e in ipairs(empty) do free[i] = e end
  local order = { special = 1, reagent = 2, general = 3 }
  table.sort(free, function(a, b)
    if a.kind ~= b.kind then return order[a.kind] < order[b.kind] end
    if a.bag ~= b.bag then return a.bag < b.bag end
    return a.slot < b.slot
  end)
  return function(id, count)
    local r = room[id] or 0
    if r >= count then
      room[id] = r - count
      return true
    end
    for i, spot in ipairs(free) do
      if Takes(spot.kind, spot.family, id) then
        table.remove(free, i)
        local most = Facts(id).stack
        room[id] = max(0, most - (count - r))
        return true
      end
    end
    return false
  end
end

-- The first loot item that won't fit, with every earlier one booked first.
local function FindTarget(stacks, empty)
  local place = Placer(stacks, empty)
  for _, item in ipairs(LootItems()) do
    if not place(item.id, item.count) then return item end
  end
  return nil
end

local function FitsAlone(item, stacks, empty)
  return Placer(stacks, empty)(item.id, item.count)
end

-- The ways to make room for `item`, best first.
local function FindOptions(item, stacks, empty)
  local o = {}
  -- 1. Combine: a whole part stack, in a slot the loot could use, onto another part stack of the same item.
  local parts = {}
  for _, s in ipairs(stacks) do
    local most = Facts(s.id).stack
    if most > 1 and s.count < most and not s.locked then
      parts[s.id] = parts[s.id] or {}
      table.insert(parts[s.id], s)
    end
  end
  local best
  for id, list in pairs(parts) do
    if #list >= 2 then
      local most = Facts(id).stack
      table.sort(list, function(a, b) return a.count < b.count end)
      for _, from in ipairs(list) do
        if Takes(from.kind, from.family, item.id) then
          for j = #list, 1, -1 do
            local to = list[j]
            if to ~= from and from.count + to.count <= most then
              if not best or from.count < best.from.count then
                best = { from = from, to = { bag = to.bag, slot = to.slot, id = id, count = to.count } }
              end
              break
            end
          end
        end
      end
    end
  end
  o.combine = best
  -- 2. Move: a stack in a slot the loot could use into an empty profession or reagent bag slot that takes it.
  for _, spot in ipairs(empty) do
    if spot.kind ~= "general" and not o.move then
      for _, s in ipairs(stacks) do
        if not s.locked and s.kind == "general" and Takes(spot.kind, spot.family, s.id)
            and not IsQuestItem(s.bag, s.slot) then
          o.move = { from = s, to = { bag = spot.bag, slot = spot.slot }, bagName = BagName(spot.bag) }
          break
        end
      end
    end
  end
  -- 3. Delete the least useful stack (marked Toss, junk or no use found) whose slot the loot could use.
  for _, e in ipairs(Candidates(stacks)) do
    if e.group <= 3 and not e.locked and Takes(e.kind, e.family, item.id) then
      o.delete = e
      break
    end
  end
  return o
end

local function PlaceCard()
  card:ClearAllPoints()
  if LootFrame and LootFrame.IsShown and LootFrame:IsShown() then
    card:SetPoint("TOPLEFT", LootFrame, "TOPRIGHT", 8, 0)
  else
    card:SetPoint("CENTER", UIParent, "CENTER", 260, 80)
  end
end

local function ShowOptions(fits)
  local lines = {
    options.combine and { "Combine " .. options.combine.from.count .. " + " .. options.combine.to.count .. " "
      .. (options.combine.from.link or options.combine.from.name or "?"), "Combine" } or nil,
    options.move and { "Move " .. Named(options.move.from) .. " into " .. options.move.bagName, "Move" } or nil,
    options.delete and { "Delete " .. Named(options.delete) .. " (" .. (GROUP_TEXT[options.delete.group] or "")
      .. ", " .. ValueText(options.delete) .. ")", "Delete..." } or nil,
  }
  local keys = { "combine", "move", "delete" }
  local combat = InCombat()
  for i = 1, 3 do
    local r = optRows[i]
    local line = lines[i]
    if line and not fits then
      r.text:SetText(line[1])
      r.button:SetText(line[2])
      r.button:SetEnabled(not combat)
      r.key = keys[i]
      r.text:Show()
      r.button:Show()
    else
      r.key = nil
      r.text:SetText(i == 1 and not fits and not (lines[1] or lines[2] or lines[3])
        and "Nothing to combine, move or delete safely here." or "")
      r.button:Hide()
    end
  end
  takeBtn:SetEnabled(fits)
end

local function RefreshCard()
  if not card then return end
  if not On("loot_room") or dismissed or not (ns.IsOpen and ns.IsOpen("loot")) then
    if card:IsShown() then card:Hide() end
    return
  end
  local stacks, empty = ScanBags()
  local wasTarget = target
  target = FindTarget(stacks, empty)
  if not target and wasTarget then
    -- The item that didn't fit: still in the loot window? Then it fits now and Take is offered.
    for _, item in ipairs(LootItems()) do
      if item.link == wasTarget.link then target = item end
    end
  end
  if not target then
    if card:IsShown() then card:Hide() end
    return
  end
  local fits = FitsAlone(target, stacks, empty)
  options = fits and {} or FindOptions(target, stacks, empty)
  cardIcon:SetTexture(target.icon)
  local what = (target.count > 1 and (target.count .. " x ") or "") .. (target.link or target.name or "?")
  cardItem:SetText(what .. (fits and "\nfits now: Take it." or "\nwon't fit in your bags."))
  ShowOptions(fits)
  if not card:IsShown() then
    PlaceCard()
    card:Show()
  end
end

local function DoOption(key)
  local o = options[key]
  if not o then return end
  if key == "delete" then
    AskDelete(o, "loot", lootDialog)
    return
  end
  local ok, why = MoveStack(o.from, o.to)
  if ok then
    SetCardStatus((key == "combine" and "Combined " or "Moved ") .. Named(o.from) .. ". Then Take.", GOOD)
  else
    SetCardStatus(why, GOLD)
  end
end

-- Take: one LootSlot for the slot that didn't fit, only while it still holds that item.
local function Take()
  local t = target
  if not t then return end
  if not (ns.IsOpen and ns.IsOpen("loot")) then
    SetCardStatus("The loot window is closed.", GOLD)
    return
  end
  local slot
  if GetLootSlotLink and ns.str(GetLootSlotLink(t.slot)) == t.link then
    slot = t.slot
  else
    for _, item in ipairs(LootItems()) do
      if item.link == t.link then slot = item.slot end
    end
  end
  if not slot then
    SetCardStatus("That item isn't in the loot window any more.", GOLD)
    return
  end
  local stacks, empty = ScanBags()
  if not FitsAlone(t, stacks, empty) then
    SetCardStatus("Still no room for it: make room first.", GOLD)
    return
  end
  LootSlot(slot)
  SetCardStatus("Taking " .. (t.link or t.name or "it") .. ".", GOOD)
end

local function BuildCard()
  local UI = ns.UI
  card = UI.Panel(UIParent)
  card:SetSize(CARD_W, CARD_H)
  card:SetFrameStrata("DIALOG")
  card:SetClampedToScreen(true)
  card:EnableMouse(true)
  card:Hide()

  local title = UI.Text(card, "large")
  title:SetPoint("TOPLEFT", card, "TOPLEFT", 14, -12)
  title:SetText("Ironvault: Loot room")

  local close = CreateFrame("Button", nil, card, "UIPanelCloseButton")
  close:SetPoint("TOPRIGHT", card, "TOPRIGHT", -2, -2)
  close:SetScript("OnClick", function()
    dismissed = true   -- until this loot window closes
    card:Hide()
  end)

  cardIcon = card:CreateTexture(nil, "ARTWORK")
  cardIcon:SetSize(32, 32)
  cardIcon:SetPoint("TOPLEFT", card, "TOPLEFT", 14, -40)
  cardItem = UI.Text(card, "normal")
  cardItem:SetPoint("TOPLEFT", card, "TOPLEFT", 54, -42)
  cardItem:SetWidth(CARD_W - 70)
  cardItem:SetWordWrap(true)

  for i = 1, 3 do
    local r = {}
    r.text = UI.Text(card, "small")
    r.text:SetPoint("TOPLEFT", card, "TOPLEFT", 14, -88 - (i - 1) * 30)
    r.text:SetWidth(CARD_W - 130)
    r.text:SetWordWrap(true)
    r.button = UI.Button(card, "", 92, function() DoOption(r.key) end)
    r.button:SetPoint("TOPRIGHT", card, "TOPRIGHT", -14, -84 - (i - 1) * 30)
    r.button:Hide()
    optRows[i] = r
  end

  takeBtn = UI.Button(card, "Take", 110, Take)
  takeBtn:SetPoint("BOTTOMLEFT", card, "BOTTOMLEFT", 14, 40)
  roomBtn = UI.Button(card, "Make room...", 110, function()
    if not ns.OpenMakeRoom() then SetCardStatus("Make room is switched off in the settings.", GOLD) end
  end)
  roomBtn:SetPoint("LEFT", takeBtn, "RIGHT", 8, 0)

  cardStatus = UI.Text(card, "small", GREY)
  cardStatus:SetPoint("BOTTOMLEFT", card, "BOTTOMLEFT", 14, 12)
  cardStatus:SetWidth(CARD_W - 28)
  cardStatus:SetWordWrap(true)

  lootDialog = UI.Dialog(card, "Delete")
  dialogs[#dialogs + 1] = lootDialog
  card:SetScript("OnHide", function()
    if pending and pending.where == "loot" then pending = nil end
  end)
end

---------------------------------------------------------------------------------------------------
-- Messages and refreshing
---------------------------------------------------------------------------------------------------

SayIn = function(where, text, colour)
  if where == "loot" then SetCardStatus(text, colour) else SetStatus(text, colour) end
end

RefreshAll = function()
  if win and win:IsShown() then RefreshRoom() end
  if card and card:IsShown() then RefreshCard() end
end

---------------------------------------------------------------------------------------------------
-- Events (display only: they show, hide or refresh the window and the card; none of them acts)
---------------------------------------------------------------------------------------------------

local function MerchantShown()
  if not On("make_room") then return end
  if win and win:IsShown() then
    RefreshRoom()
    return
  end
  if GeneralFree() <= AUTO_FREE then ns.OpenMakeRoom(true) end
end

local function MerchantClosed()
  if win and win:IsShown() then
    if autoOpened then win:Hide() else RefreshRoom() end
  end
end

ns.On("MERCHANT_SHOW", MerchantShown)
ns.On("MERCHANT_CLOSED", MerchantClosed)
ns.On("PLAYER_INTERACTION_MANAGER_FRAME_SHOW", function(_, kind)
  local E = Enum and Enum.PlayerInteractionType
  if E and ns.plain(kind) == E.Merchant then MerchantShown() end
end)
ns.On("PLAYER_INTERACTION_MANAGER_FRAME_HIDE", function(_, kind)
  local E = Enum and Enum.PlayerInteractionType
  if E and ns.plain(kind) == E.Merchant then MerchantClosed() end
end)

-- Other windows change whether Sell is possible.
for _, e in ipairs({ "MAIL_SHOW", "MAIL_CLOSED", "TRADE_SHOW", "TRADE_CLOSED", "BANKFRAME_OPENED",
                     "BANKFRAME_CLOSED", "AUCTION_HOUSE_SHOW", "AUCTION_HOUSE_CLOSED",
                     "PLAYER_REGEN_DISABLED", "PLAYER_REGEN_ENABLED" }) do
  ns.On(e, function()
    if win and win:IsShown() then ShowRows() end
    if card and card:IsShown() then RefreshCard() end
  end)
end

ns.On("BAG_UPDATE_DELAYED", function()
  RefreshAll()
  -- Room made while the loot window is open: the card may need to show (or go).
  if card and not card:IsShown() and ns.IsOpen and ns.IsOpen("loot") then RefreshCard() end
end)

local function LootChanged()
  if not On("loot_room") then return end
  if not card then BuildCard() end
  RefreshCard()
end

ns.On("LOOT_OPENED", function()
  dismissed = false
  target = nil
  if card then SetCardStatus("") end
  LootChanged()
end)
ns.On("LOOT_SLOT_CLEARED", LootChanged)
ns.On("LOOT_SLOT_CHANGED", LootChanged)
ns.On("LOOT_CLOSED", function()
  target = nil
  dismissed = false
  if card and card:IsShown() then card:Hide() end
end)

-- Marks and verdicts changed: the list and the card show the new state.
if type(ns.OnVerdictsChanged) == "function" then
  ns.OnVerdictsChanged(function() RefreshAll() end)
end

if type(ns.OnSettingChanged) == "function" then
  ns.OnSettingChanged("make_room", function(v)
    if not v then ns.CloseMakeRoom() end
  end)
  ns.OnSettingChanged("loot_room", function(v)
    if not v and card then card:Hide() end
  end)
end

-- For the settings panel's "Open Make room" button (Settings.lua).
ns.Rooms = {
  OpenMakeRoom = function() return ns.OpenMakeRoom() end,
  CloseMakeRoom = function() return ns.CloseMakeRoom() end,
  ToggleMakeRoom = function() return ns.ToggleMakeRoom() end,
}
