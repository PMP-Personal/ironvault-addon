--[[
Ironvault - BagPanel.lua

The left side of the Ironvault Sell tab: the items in your bags that can go on the auction house, shown
as icons grouped by item category. Soulbound items and anything the game says can't be auctioned are left
out. Quest items the game does let you auction (the Green Hills of Stranglethorn pages) are shown. Groups can be collapsed; that is remembered in IronvaultDB.ui.sell.collapsed.

SAFETY (docs/auction-ui-plan.md, section 1):
  * Reads bag slots with plain getters only (ns.ContainerInfo, C_Item.GetItemInfoInstant, the game's
    "can this be sold" check). It never searches, posts or acts: selecting an item only tells the Sell
    tab, which decides what a click does.
  * Refreshes after BAG_UPDATE_DELAYED, coalesced with ns.Debounce, and only while the panel is shown.
  * Unnamed frames only, no per-frame scripts, no timers of its own.

API (used by Selling.lua):
  ns.BagPanel.State() -> IronvaultDB.ui.sell (created when missing)
  ns.BagPanel.Create(parent, width, onSelect, onRefresh) -> panel
    onSelect(entry, byClick)   a new selection; byClick is true only for a real click on an icon
    onRefresh(entry | nil)     the bags changed; entry is the re-read selected item (nil when it is gone)
  panel.frame, panel:Refresh(), panel:Select(entry, byClick), panel:SelectNext(), panel:Selected(),
  panel:SelectByItemID(id), panel:SelectByKey(key), panel:NextKey(key)
  entry = { key=, itemID=, link=, name=, icon=, quality=, count=, maxStack=, commodity=, suffix=,
            bag=, slot=, location=, category= }
]]

local _, ns = ...
ns.loaded["BagPanel.lua"] = true

ns.BagPanel = ns.BagPanel or {}
local BP = ns.BagPanel

local SIZE = 30          -- icon size
local GAP = 4
local PAD = 6
local HEADER_H = 18
local WHEEL_STEP = 40

local floor, max, min = math.floor, math.max, math.min

local QUEST_CLASS = (Enum and Enum.ItemClass and Enum.ItemClass.Questitem) or 12

---------------------------------------------------------------------------------------------------
-- Saved UI state
---------------------------------------------------------------------------------------------------

local fallbackState = { collapsed = {} }

function BP.State()
  local db = ns.db
  if type(db) ~= "table" then return fallbackState end
  if type(db.ui) ~= "table" then db.ui = {} end
  if type(db.ui.sell) ~= "table" then db.ui.sell = {} end
  local s = db.ui.sell
  if type(s.collapsed) ~= "table" then s.collapsed = {} end
  return s
end

---------------------------------------------------------------------------------------------------
-- Reading the bags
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

local function MakeLocation(bag, slot)
  if not (ItemLocation and ItemLocation.CreateFromBagAndSlot) then return nil end
  local ok, loc = pcall(ItemLocation.CreateFromBagAndSlot, ItemLocation, bag, slot)
  if not ok or type(loc) ~= "table" then return nil end
  if loc.IsValid then
    local okV, valid = pcall(loc.IsValid, loc)
    if not okV or not valid then return nil end
  end
  return loc
end

-- classID, category name
local function Category(idOrLink)
  local classID
  local fn = (C_Item and C_Item.GetItemInfoInstant) or GetItemInfoInstant
  if fn then
    local ok, _, _, _, _, _, cls = pcall(fn, idOrLink)
    if ok then classID = ns.num(cls) end
  end
  local name
  if classID then
    local info = (C_Item and C_Item.GetItemClassInfo) or GetItemClassInfo
    if info then
      local ok, n = pcall(info, classID)
      if ok then name = ns.str(n) end
    end
  end
  return classID, name or "Other"
end

local function MaxStack(id)
  if C_Item and C_Item.GetItemMaxStackSize then
    local ok, n = pcall(C_Item.GetItemMaxStackSize, id)
    if ok and ns.num(n) then return n end
  end
  local fn = (C_Item and C_Item.GetItemInfo) or GetItemInfo
  if fn then
    local ok, _, _, _, _, _, _, _, stack = pcall(fn, id)
    if ok and ns.num(stack) then return stack end
  end
  return 1
end

-- Can this bag item go on the auction house? Soulbound items never; then the game's own check. Some quest items
-- can (the Green Hills of Stranglethorn pages): they are shown only when the game itself can say so.
local function Sellable(loc, info, classID)
  if info.isBound then return false end
  if classID == QUEST_CLASS and not (C_AuctionHouse and C_AuctionHouse.IsSellItemValid) then return false end
  if ns.AH and ns.AH.IsSellItemValid then
    local ok, v = pcall(ns.AH.IsSellItemValid, loc)
    if ok then return v and true or false end
  end
  local api = C_AuctionHouse
  if api and api.IsSellItemValid then
    local ok, v = pcall(api.IsSellItemValid, loc, false)   -- false: no error text from the game
    if ok then return v and true or false end
  end
  return true
end

local function IsCommodity(loc, maxStack)
  if ns.AH and ns.AH.IsCommodity then
    local ok, v = pcall(ns.AH.IsCommodity, loc)
    if ok and v ~= nil then return v and true or false end
  end
  return (maxStack or 1) > 1   -- a guess when the gateway can't say
end

-- All sellable items, merged: commodities by item id, other items by item id and random suffix.
local function Collect()
  local map, list = {}, {}
  for _, bag in ipairs(BagIds()) do
    for slot = 1, NumSlots(bag) do
      local info = ns.ContainerInfo(bag, slot)
      local id = info and ns.num(info.itemID)
      if id then
        local link = ns.str(info.hyperlink)
        local classID, catName = Category(link or id)
        local loc = MakeLocation(bag, slot)
        if loc and Sellable(loc, info, classID) then
          local suffix = ns.LinkSuffix(link)
          local maxStack = MaxStack(id)
          local commodity = IsCommodity(loc, maxStack)
          local key
          if commodity then key = "c" .. id else key = id .. ":" .. suffix end
          local count = ns.num(info.stackCount) or 1
          local e = map[key]
          if e then
            e.count = e.count + count
          else
            e = {
              key = key, itemID = id, link = link, suffix = suffix,
              name = (link and link:match("%[(.-)%]")) or ("item " .. id),
              icon = info.iconFileID, quality = ns.num(info.quality),
              count = count, maxStack = maxStack, commodity = commodity,
              bag = bag, slot = slot, location = loc, category = catName,
            }
            map[key] = e
            list[#list + 1] = e
          end
        end
      end
    end
  end
  return list
end

-- { {name=, entries={...}}, ... } sorted by category name, entries by name.
local function Group(list)
  local byName, groups = {}, {}
  for _, e in ipairs(list) do
    local g = byName[e.category]
    if not g then
      g = { name = e.category, entries = {} }
      byName[e.category] = g
      groups[#groups + 1] = g
    end
    g.entries[#g.entries + 1] = e
  end
  table.sort(groups, function(a, b) return a.name < b.name end)
  for _, g in ipairs(groups) do
    table.sort(g.entries, function(a, b)
      if a.name ~= b.name then return a.name < b.name end
      return a.key < b.key
    end)
  end
  return groups
end

---------------------------------------------------------------------------------------------------
-- Widgets (pooled; one set per panel)
---------------------------------------------------------------------------------------------------

local function QualityColour(q)
  local c = q and ITEM_QUALITY_COLORS and ITEM_QUALITY_COLORS[q]
  if c then return c.r, c.g, c.b end
  return 0.6, 0.6, 0.6
end

local function NewIcon(panel)
  local b = CreateFrame("Button", nil, panel.content)
  b:SetSize(SIZE, SIZE)
  b.icon = b:CreateTexture(nil, "ARTWORK")
  b.icon:SetAllPoints()
  b.border = b:CreateTexture(nil, "OVERLAY")
  b.border:SetTexture("Interface\\Common\\WhiteIconFrame")
  b.border:SetAllPoints()
  b.mark = b:CreateTexture(nil, "OVERLAY")
  b.mark:SetTexture("Interface\\Buttons\\CheckButtonHilight")
  b.mark:SetBlendMode("ADD")
  b.mark:SetAllPoints()
  b.mark:Hide()
  b.count = b:CreateFontString(nil, "OVERLAY", "NumberFontNormal")
  b.count:SetPoint("BOTTOMRIGHT", -1, 2)
  b:SetHighlightTexture("Interface\\Buttons\\ButtonHilight-Square", "ADD")
  b:RegisterForClicks("LeftButtonUp")
  b:SetScript("OnClick", function(self)
    ns.Safe("sell bag click", function()
      if self.entry then panel:Select(self.entry, true) end
    end)
  end)
  b:SetScript("OnEnter", function(self)
    ns.Safe("sell bag tooltip", function()
      local e = self.entry
      if not e or not GameTooltip then return end
      GameTooltip:SetOwner(self, "ANCHOR_RIGHT")
      if e.bag and e.slot then
        GameTooltip:SetBagItem(e.bag, e.slot)
      elseif e.link then
        GameTooltip:SetHyperlink(e.link)
      end
      GameTooltip:Show()
    end)
  end)
  b:SetScript("OnLeave", function()
    if GameTooltip then GameTooltip:Hide() end
  end)
  return b
end

local function NewHeader(panel)
  local h = CreateFrame("Button", nil, panel.content)
  h:SetHeight(HEADER_H)
  h.text = h:CreateFontString(nil, "OVERLAY", "GameFontNormalSmall")
  h.text:SetPoint("LEFT", 2, 0)
  h.text:SetJustifyH("LEFT")
  h:SetHighlightTexture("Interface\\QuestFrame\\UI-QuestTitleHighlight", "ADD")
  h:RegisterForClicks("LeftButtonUp")
  h:SetScript("OnClick", function(self)
    ns.Safe("sell group click", function()
      if not self.group then return end
      local collapsed = BP.State().collapsed
      if collapsed[self.group] then collapsed[self.group] = nil else collapsed[self.group] = true end
      panel:Layout()
    end)
  end)
  return h
end

---------------------------------------------------------------------------------------------------
-- The panel
---------------------------------------------------------------------------------------------------

local Panel = {}
Panel.__index = Panel

local panels = {}   -- every panel made (one in practice), for the bag event

function Panel:Selected()
  return self.selected
end

function Panel:Layout()
  local collapsed = BP.State().collapsed
  local width = self.width
  local cols = max(1, floor((width - 2 * PAD + GAP) / (SIZE + GAP)))
  local y = 2
  local iconN, headerN = 0, 0
  local order = {}
  for _, g in ipairs(self.groups or {}) do
    headerN = headerN + 1
    local h = self.headers[headerN]
    if not h then
      h = NewHeader(self)
      self.headers[headerN] = h
    end
    h.group = g.name
    local closed = collapsed[g.name] and true or false
    h.text:SetText(string.format("%s %s (%d)", closed and "[+]" or "[-]", g.name, #g.entries))
    h:ClearAllPoints()
    h:SetPoint("TOPLEFT", self.content, "TOPLEFT", PAD - 2, -y)
    h:SetWidth(width - 2 * PAD)
    h:Show()
    y = y + HEADER_H + 2
    if not closed then
      local rows = 0
      for i, e in ipairs(g.entries) do
        iconN = iconN + 1
        local b = self.icons[iconN]
        if not b then
          b = NewIcon(self)
          self.icons[iconN] = b
        end
        local col = (i - 1) % cols
        local row = floor((i - 1) / cols)
        rows = row + 1
        b.entry = e
        e.y = y + row * (SIZE + GAP)
        b.icon:SetTexture(e.icon)
        b.border:SetVertexColor(QualityColour(e.quality))
        b.count:SetText(e.count > 1 and tostring(e.count) or "")
        if self.selected and self.selected.key == e.key then b.mark:Show() else b.mark:Hide() end
        b:ClearAllPoints()
        b:SetPoint("TOPLEFT", self.content, "TOPLEFT", PAD + col * (SIZE + GAP), -e.y)
        b:Show()
        order[#order + 1] = e
      end
      y = y + rows * (SIZE + GAP) + 4
    end
  end
  for i = iconN + 1, #self.icons do
    self.icons[i].entry = nil
    self.icons[i]:Hide()
  end
  for i = headerN + 1, #self.headers do
    self.headers[i].group = nil
    self.headers[i]:Hide()
  end
  self.order = order
  if #(self.groups or {}) == 0 then self.empty:Show() else self.empty:Hide() end
  self.content:SetHeight(max(y, 1))
  self:ClampScroll()
end

function Panel:ClampScroll()
  local s = self.scroll
  local top = max(0, self.content:GetHeight() - s:GetHeight())
  local v = s:GetVerticalScroll()
  if v > top then s:SetVerticalScroll(top) elseif v < 0 then s:SetVerticalScroll(0) end
end

function Panel:ScrollTo(e)
  if not e or not e.y then return end
  local s = self.scroll
  local v, h = s:GetVerticalScroll(), s:GetHeight()
  if e.y < v then
    s:SetVerticalScroll(max(0, e.y - HEADER_H - 4))
  elseif e.y + SIZE > v + h then
    s:SetVerticalScroll(e.y + SIZE - h + 4)
  end
  self:ClampScroll()
end

-- Marks the selected icon without re-laying out everything.
function Panel:Mark()
  for _, b in ipairs(self.icons) do
    if b.entry and self.selected and b.entry.key == self.selected.key then b.mark:Show() else b.mark:Hide() end
  end
end

function Panel:Select(e, byClick)
  self.selected = e
  self.selKey = e and e.key or nil
  self:Mark()
  if e then self:ScrollTo(e) end
  if self.onSelect then self.onSelect(e, byClick and true or false) end
end

-- The item after the selected one in the shown order (collapsed groups are skipped). Selects only.
function Panel:SelectNext()
  local order = self.order or {}
  if #order == 0 then return self:Select(nil, false) end
  local cur = self.selected and self.selected.key
  for i, e in ipairs(order) do
    if e.key == cur then
      local nxt = order[i + 1]
      if nxt then return self:Select(nxt, false) end
      return self:Select(nil, false)   -- that was the last one
    end
  end
  return self:Select(order[1], false)
end

function Panel:SelectByItemID(id)
  for _, e in ipairs(self.order or {}) do
    if e.itemID == id then return self:Select(e, false) end
  end
end

-- Selects the entry with this key, if it is shown. Selects only.
function Panel:SelectByKey(key)
  for _, e in ipairs(self.order or {}) do
    if e.key == key then return self:Select(e, false) end
  end
end

-- The key of the entry shown after the one with this key, or nil.
function Panel:NextKey(key)
  local order = self.order or {}
  for i, e in ipairs(order) do
    if e.key == key then return order[i + 1] and order[i + 1].key or nil end
  end
  return nil
end

function Panel:Refresh()
  self.dirty = false
  local list = Collect()
  self.groups = Group(list)
  local found
  if self.selKey then
    for _, e in ipairs(list) do
      if e.key == self.selKey then found = e break end
    end
  end
  self.selected = found
  self.selKey = found and found.key or nil
  self:Layout()
  if self.onRefresh then self.onRefresh(found) end
end

function Panel:OnBagsChanged()
  if self.frame:IsVisible() then
    ns.Debounce("sell bag panel", 0.2, function()
      if self.frame:IsVisible() then self:Refresh() else self.dirty = true end
    end)
  else
    self.dirty = true
  end
end

function BP.Create(parent, width, onSelect, onRefresh)
  local self = setmetatable({}, Panel)
  self.width = width
  self.onSelect = onSelect
  self.onRefresh = onRefresh
  self.icons, self.headers, self.order = {}, {}, {}
  self.dirty = true

  local frame = (ns.UI and ns.UI.Panel) and ns.UI.Panel(parent) or CreateFrame("Frame", nil, parent)
  frame:SetWidth(width)
  self.frame = frame

  local scroll = CreateFrame("ScrollFrame", nil, frame)
  scroll:SetPoint("TOPLEFT", frame, "TOPLEFT", 2, -4)
  scroll:SetPoint("BOTTOMRIGHT", frame, "BOTTOMRIGHT", -2, 4)
  self.scroll = scroll

  local content = CreateFrame("Frame", nil, scroll)
  content:SetWidth(width - 4)
  content:SetHeight(1)
  scroll:SetScrollChild(content)
  self.content = content

  scroll:EnableMouseWheel(true)
  scroll:SetScript("OnMouseWheel", function(s, delta)
    ns.Safe("sell bag scroll", function()
      s:SetVerticalScroll(s:GetVerticalScroll() - delta * WHEEL_STEP)
      self:ClampScroll()
    end)
  end)

  local empty = frame:CreateFontString(nil, "OVERLAY", "GameFontDisableSmall")
  empty:SetPoint("TOPLEFT", frame, "TOPLEFT", 8, -10)
  empty:SetPoint("RIGHT", frame, "RIGHT", -8, 0)
  empty:SetJustifyH("LEFT")
  empty:SetText("No items in your bags can go on the auction house.")
  empty:Hide()
  self.empty = empty

  frame:HookScript("OnShow", function()
    ns.Safe("sell bag show", function()
      if self.dirty then self:Refresh() end
    end)
  end)

  panels[#panels + 1] = self
  return self
end

ns.On("BAG_UPDATE_DELAYED", function()
  for _, p in ipairs(panels) do p:OnBagsChanged() end
end)

-- The game's "can this be sold" answer changes once the auction house is open.
if ns.AH and ns.AH.Subscribe then
  ns.AH.Subscribe("show", function()
    for _, p in ipairs(panels) do
      p.dirty = true
      if p.frame:IsVisible() then p:OnBagsChanged() end
    end
  end)
end
