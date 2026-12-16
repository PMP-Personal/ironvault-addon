--[[
Ironvault - BagMarks.lua

Outlines on bag slots (docs/auction-ui-contracts.md section 11.4), so what an item is for shows without
hovering it:
  green  Keep: your own Keep mark, or the verdict found a use (quest, craft, gear, use)
  red    your own Toss mark
  grey   junk (grey quality, or nothing found and a merchant buys it)
  none   nothing found, or the verdict can't tell yet

The verdict comes from Verdict.lua (ns.Verdict, contract 11.2). Without it only grey items are outlined.

Where the outlines are drawn:
  * Blizzard's bags (the combined bag and the single bag windows): post-hooks on their redraw (each bag
    window's UpdateItems, or the older global ContainerFrame_Update) and on the functions that open bags,
    plus BAG_UPDATE_DELAYED. The outline is four thin textures of Ironvault's own on the slot button; the
    button itself is never changed and nothing of Blizzard's is replaced.
  * EllesmereUI Bags: only through its published marking interface, EUI_Bags.RegisterItemOverlayIcon. It
    calls Ironvault's painter for every slot it draws; the outline goes on the frame it keeps above each
    slot (btn._textOverlay), as its interface asks, and Ironvault keeps its own state in its own tables.

SAFETY (Core.lua, docs/addon-format.md section 1, contract 11.0): display only. Post-hooks (ns.Hook, i.e.
hooksecurefunc) only paint; nothing is called back, clicked, moved or used. No timers, no OnUpdate, no
SetScript/HookScript on anyone else's frames. Setting: bag_marks (missing = on).

Shared: ns.BagMarkKind(verdict, quality) -> "toss" | "keep" | "junk" | nil and ns.RefreshBagMarks().
Outlines are repainted when Verdict.lua says verdicts changed (ns.OnVerdictsChanged: a mark, a quest, a
recipe, the level), when bags change and when the bag_marks setting changes.
]]

local _, ns = ...
ns.loaded["BagMarks.lua"] = true

local COLOURS = {
  keep = { 0.2, 0.9, 0.25 },
  toss = { 0.95, 0.2, 0.2 },
  junk = { 0.62, 0.62, 0.62 },
}
local EDGE = 2          -- outline thickness in pixels
local INSET = 1         -- from the slot's edge
local EUI_ID = "Ironvault"

---------------------------------------------------------------------------------------------------
-- Verdicts (Verdict.lua caches them and says when they change: ns.OnVerdictsChanged)
---------------------------------------------------------------------------------------------------

local function Enabled()
  if type(ns.Setting) ~= "function" then return true end
  local ok, v = pcall(ns.Setting, "bag_marks")
  return not ok or v ~= false
end

local verdictFailed = false

local function VerdictOf(id, link)
  if not ns.Verdict then return nil end
  local ok, got = pcall(ns.Verdict, id, link)
  if not ok then
    if not verdictFailed then
      verdictFailed = true
      ns.LogError("bagmarks:verdict", got)
    end
    return nil
  end
  return type(got) == "table" and got or nil
end

-- What a slot's outline says. The player's own mark comes first, then a use, then junk.
function ns.BagMarkKind(v, quality)
  if type(v) ~= "table" then
    if quality == 0 then return "junk" end
    return nil
  end
  if v.mark == "toss" then return "toss" end
  if v.mark == "keep" or v.keep == true then return "keep" end
  if v.junk then return "junk" end
  return nil
end

---------------------------------------------------------------------------------------------------
-- Outlines (Ironvault's own textures, tracked in Ironvault's own tables)
---------------------------------------------------------------------------------------------------

local outlines = {}   -- button -> { 4 edge textures }

local function MakeOutline(button, host)
  local o = outlines[button]
  if o then return o end
  local anchor = (host ~= button) and host or button
  o = {}
  for i = 1, 4 do
    local t = host:CreateTexture(nil, "OVERLAY", nil, 7)
    t:Hide()
    o[i] = t
  end
  o[1]:SetPoint("TOPLEFT", anchor, "TOPLEFT", INSET, -INSET)
  o[1]:SetPoint("TOPRIGHT", anchor, "TOPRIGHT", -INSET, -INSET)
  o[1]:SetHeight(EDGE)
  o[2]:SetPoint("BOTTOMLEFT", anchor, "BOTTOMLEFT", INSET, INSET)
  o[2]:SetPoint("BOTTOMRIGHT", anchor, "BOTTOMRIGHT", -INSET, INSET)
  o[2]:SetHeight(EDGE)
  o[3]:SetPoint("TOPLEFT", anchor, "TOPLEFT", INSET, -INSET)
  o[3]:SetPoint("BOTTOMLEFT", anchor, "BOTTOMLEFT", INSET, INSET)
  o[3]:SetWidth(EDGE)
  o[4]:SetPoint("TOPRIGHT", anchor, "TOPRIGHT", -INSET, -INSET)
  o[4]:SetPoint("BOTTOMRIGHT", anchor, "BOTTOMRIGHT", -INSET, INSET)
  o[4]:SetWidth(EDGE)
  outlines[button] = o
  return o
end

local function SetOutline(button, host, kind)
  local colour = kind and COLOURS[kind]
  local o = outlines[button]
  if not colour then
    if o then
      for i = 1, 4 do o[i]:Hide() end
    end
    return
  end
  o = o or MakeOutline(button, host or button)
  for i = 1, 4 do
    o[i]:SetColorTexture(colour[1], colour[2], colour[3], 0.9)
    o[i]:Show()
  end
end

-- The outline kind for whatever is in a bag slot now (nil for an empty slot or when switched off).
local function KindAt(bag, slot, link)
  if not Enabled() or not bag or not slot or slot < 1 then return nil end
  local info = ns.ContainerInfo and ns.ContainerInfo(bag, slot)
  local id = info and ns.num(info.itemID)
  if not id then return nil end
  return ns.BagMarkKind(VerdictOf(id, link or ns.str(info.hyperlink)), ns.num(info.quality))
end

---------------------------------------------------------------------------------------------------
-- Blizzard's bags
---------------------------------------------------------------------------------------------------

local function BlizzardFrames()
  local list = {}
  if ContainerFrameCombinedBags then list[#list + 1] = ContainerFrameCombinedBags end
  for i = 1, 20 do
    local f = _G["ContainerFrame" .. i]
    if not f then break end
    list[#list + 1] = f
  end
  return list
end

local function ButtonsOf(frame)
  if type(frame.Items) == "table" then return frame.Items end
  local list = {}
  local name = frame.GetName and frame:GetName()
  if not name then return list end
  for i = 1, 40 do
    local b = _G[name .. "Item" .. i]
    if not b then break end
    list[#list + 1] = b
  end
  return list
end

local function SlotOf(button)
  local bag
  if button.GetBagID then
    local ok, b = pcall(button.GetBagID, button)
    if ok then bag = ns.num(b) end
  end
  if bag == nil then
    local parent = button.GetParent and button:GetParent()
    bag = parent and parent.GetID and ns.num(parent:GetID()) or nil
  end
  local slot = button.GetID and ns.num(button:GetID()) or nil
  return bag, slot
end

local function PaintFrame(frame)
  if type(frame) ~= "table" or not frame.IsShown or not frame:IsShown() then return end
  for _, button in pairs(ButtonsOf(frame)) do
    if type(button) == "table" and button.IsShown then
      if button:IsShown() then
        local bag, slot = SlotOf(button)
        SetOutline(button, button, KindAt(bag, slot))
      else
        SetOutline(button, button, nil)
      end
    end
  end
end

local function PaintBlizzard()
  for _, f in ipairs(BlizzardFrames()) do PaintFrame(f) end
end

local hookedFrames = {}
local hookedGlobals = false

local function HookBlizzard()
  for _, f in ipairs(BlizzardFrames()) do
    if not hookedFrames[f] then
      hookedFrames[f] = true
      if type(f.UpdateItems) == "function" then
        ns.Hook(f, "UpdateItems", function(self) PaintFrame(self) end)
      end
    end
  end
  if hookedGlobals then return end
  hookedGlobals = true
  -- Older clients redraw every bag window through this one global function.
  ns.Hook(nil, "ContainerFrame_Update", function(frame) PaintFrame(frame) end)
  -- Opening bags: paint once they are shown (each hook runs after Blizzard's own function).
  for _, name in ipairs({ "OpenAllBags", "ToggleAllBags", "OpenBag", "ToggleBag", "OpenBackpack", "ToggleBackpack" }) do
    ns.Hook(nil, name, PaintBlizzard)
  end
end

---------------------------------------------------------------------------------------------------
-- EllesmereUI Bags (its published interface only)
---------------------------------------------------------------------------------------------------

local euiPlaces = {}   -- button -> { bag =, slot =, host = } as last painted
local euiRegistered = false

local function EuiPaint(btn, data)
  if type(btn) ~= "table" then return end
  local host = btn._textOverlay or btn
  local bag = type(data) == "table" and ns.num(data.bag) or nil
  local slot = type(data) == "table" and ns.num(data.slot) or nil
  local info = type(data) == "table" and data.info or nil
  if not info or not bag or not slot or slot < 1 then
    euiPlaces[btn] = nil
    SetOutline(btn, host, nil)
    return
  end
  local place = euiPlaces[btn] or {}
  place.bag, place.slot, place.host = bag, slot, host
  euiPlaces[btn] = place
  local kind
  if Enabled() then
    local id = ns.num(info.itemID)
    if id then
      local link = ns.str(data.itemLink) or ns.str(info.hyperlink)
      kind = ns.BagMarkKind(VerdictOf(id, link), ns.num(info.quality))
    end
  end
  SetOutline(btn, host, kind)
end

local function RegisterEllesmere()
  if euiRegistered then return end
  local E = EUI_Bags
  if type(E) ~= "table" or type(E.RegisterItemOverlayIcon) ~= "function" then return end
  euiRegistered = true
  E.RegisterItemOverlayIcon(EUI_ID, function(btn, data)
    ns.Safe("bagmarks:eui", EuiPaint, btn, data)
  end)
end

local function PaintEllesmere()
  for btn, place in pairs(euiPlaces) do
    if btn.IsVisible and btn:IsVisible() then
      SetOutline(btn, place.host, KindAt(place.bag, place.slot))
    end
  end
end

---------------------------------------------------------------------------------------------------
-- Refreshing
---------------------------------------------------------------------------------------------------

-- Repaints every outline Ironvault has drawn, with the current verdicts. Display only.
function ns.RefreshBagMarks()
  if not Enabled() then
    for button in pairs(outlines) do SetOutline(button, nil, nil) end
    return
  end
  PaintBlizzard()
  PaintEllesmere()
end

ns.On("PLAYER_LOGIN", function()
  HookBlizzard()
  RegisterEllesmere()
end)

-- EllesmereUI Bags may load after Ironvault.
ns.On("ADDON_LOADED", function()
  if ns.char then RegisterEllesmere() end
end)

ns.On("BAG_UPDATE_DELAYED", function()
  if Enabled() then PaintBlizzard() end
end)

-- A mark, a quest, a recipe or the level changed (Verdict.lua tells, after bursts of events once).
if type(ns.OnVerdictsChanged) == "function" then
  ns.OnVerdictsChanged(function() ns.RefreshBagMarks() end)
end

if type(ns.OnSettingChanged) == "function" then
  ns.OnSettingChanged("bag_marks", function() ns.RefreshBagMarks() end)
end
