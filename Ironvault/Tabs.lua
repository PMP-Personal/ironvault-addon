--[[
Ironvault - Tabs.lua

Ironvault's own tabs in the auction house ("Ironvault Sell", "Ironvault Shop"), attached with the
embedded LibAHTab (MIT, unchanged): our own tab buttons plus the library's post-hook on
AuctionHouseFrame:SetDisplayMode. Blizzard's tabs are never touched, so nothing is tainted.

  ns.Tabs.Register{ id=, label=, order=, enabled=fn, build=fn(frame), header=? }
      id "sell" or "shop" (the values of the default_tab setting). build runs once, the first time the
      AH opens with the tab enabled; frame is the tab's own content frame inside AuctionHouseFrame.
  ns.Tabs.Select(id)     selects one of our tabs (true when it could)
  ns.Tabs.Frame(id)      the tab's content frame, or nil before the AH was opened
  ns.Tabs.IsSelected(id)

Settings honoured: sell_tab/shop_tab through each tab's enabled() (checked every time the AH opens; a
tab switched off after it was made is hidden and leaves a gap until /reload, because LibAHTab can't
remove tabs), default_tab, small_tabs.

SAFETY: within the rules in Core.lua. Only frames of our own are created and changed. No OnUpdate,
no timers. LibAHTab names its tab buttons globally ("LibAHFrame-1.0-Ironvault-<id>").
]]

local addonName, ns = ...
ns.loaded["Tabs.lua"] = true

local Tabs = {}
ns.Tabs = Tabs

local ID_PREFIX = "Ironvault-"
local SMALL_MIN, SMALL_PAD = 40, 16

local defs = {}     -- registered tabs, sorted by order when the AH opens
local byId = {}

function Tabs.Register(def)
  if type(def) ~= "table" or type(def.id) ~= "string" or byId[def.id] then return end
  def.order = tonumber(def.order) or (#defs + 1) * 10
  defs[#defs + 1] = def
  byId[def.id] = def
end

local function Lib()
  if not LibStub then return nil end
  return LibStub("LibAHTab-1-0", true)
end

local function Enabled(def)
  if type(def.enabled) ~= "function" then return true end
  local ok, v = pcall(def.enabled)
  if not ok then
    ns.LogError("tabs:enabled:" .. def.id, v)
    return true
  end
  return v and true or false
end

local function Small()
  return ns.Setting and ns.Setting("small_tabs") and true or false
end

-- Narrow buttons when small_tabs is on; the width LibAHTab gave them otherwise.
local function ApplySize(def)
  local b = def.button
  if not b then return end
  if Small() then
    local fs = b.GetFontString and b:GetFontString()
    local w = fs and fs:GetStringWidth() or 60
    b:SetWidth(math.max(SMALL_MIN, w + SMALL_PAD))
  elseif def.fullWidth then
    b:SetWidth(def.fullWidth)
  end
end

local function Create(def, lib)
  local frame = CreateFrame("Frame", nil, AuctionHouseFrame)
  frame:SetPoint("TOPLEFT", AuctionHouseFrame, "TOPLEFT", 4, -28)
  frame:SetPoint("BOTTOMRIGHT", AuctionHouseFrame, "BOTTOMRIGHT", -4, 27)
  frame:Hide()
  local tabID = ID_PREFIX .. def.id
  local label = def.label or def.id
  lib:CreateTab(tabID, frame, label, def.header or label)
  def.frame = frame
  def.tabID = tabID
  def.button = lib:GetButton(tabID)
  if def.button then
    def.fullWidth = def.button:GetWidth()
    -- The tab template may size itself again when shown; keep the narrow size after it.
    def.button:HookScript("OnShow", function()
      if Small() then ns.Safe("tabs:size", ApplySize, def) end
    end)
    ApplySize(def)
  end
  if type(def.build) == "function" then
    ns.Safe("tabs:build:" .. def.id, def.build, frame)
  end
end

-- Makes the enabled tabs that don't exist yet and shows or hides the made ones.
local function Setup()
  if not AuctionHouseFrame then return false end
  local lib = Lib()
  if not lib then return false end
  table.sort(defs, function(a, b)
    if a.order ~= b.order then return a.order < b.order end
    return a.id < b.id
  end)
  for _, def in ipairs(defs) do
    local on = Enabled(def)
    if def.button then
      def.button:SetShown(on)
      if not on and def.frame then def.frame:Hide() end
    elseif on then
      ns.Safe("tabs:create:" .. def.id, Create, def, lib)
    end
  end
  return true
end

function Tabs.Select(id)
  local def = byId[id]
  local lib = Lib()
  if not def or not def.button or not def.button:IsShown() or not lib then return false end
  lib:SetSelected(def.tabID)
  return true
end

function Tabs.Frame(id)
  local def = byId[id]
  return def and def.frame or nil
end

function Tabs.IsSelected(id)
  local def = byId[id]
  return def and def.frame and def.frame:IsShown() or false
end

-- Selects the default tab while the AH is showing and it isn't selected yet. Runs at every point the
-- AH reports being opened, because Blizzard's frame picks its own tab when it is shown.
local function ApplyDefault()
  if not (AuctionHouseFrame and AuctionHouseFrame:IsShown()) then return end
  local want = ns.Setting and ns.Setting("default_tab")
  if not want or want == "blizzard" then return end
  local def = byId[want]
  if not def or not def.frame or def.frame:IsShown() then return end
  Tabs.Select(want)
end

-- Blizzard's Auctions tab: one line of our own at the bottom (15 Dec 2026):
--   "10/17   1g 55s 48c   74s 64c   2g 30s 12c"  (counts; sold in green, unsold in red, total in white)
-- with the labels on hover (colours rather than words, to fit the bottom bar).
-- Incoming = the sold rows' "Incoming Amount" (their buyoutAmount: the whole stack, before the AH cut).
-- "Out of" = incoming plus each listed row's buyoutAmount (per unit on rows still listed, checked against
-- the posts on 15 Dec 2026) x its quantity; a bid-only row counts its current bid. Also before the cut.
-- Our own frame, parented to the Auctions tab so it shows only there; read with plain getters only,
-- refreshed on OWNED_AUCTIONS_UPDATED and when the tab is shown. Nothing of Blizzard's is changed.
local soldLine

local function OwnedSummary()
  local api = C_AuctionHouse
  if not (api and api.GetNumOwnedAuctions and api.GetOwnedAuctionInfo) then return nil end
  local okN, n = pcall(api.GetNumOwnedAuctions)
  n = okN and ns.num(n) or 0
  local SOLD = (Enum and Enum.AuctionStatus and Enum.AuctionStatus.Sold) or 1
  local sold, incoming, listed = 0, 0, 0
  for i = 1, n do
    local ok, a = pcall(api.GetOwnedAuctionInfo, i)
    if ok and type(a) == "table" then
      if ns.num(a.status) == SOLD then
        sold = sold + 1
        incoming = incoming + (ns.num(a.buyoutAmount) or 0)
      else
        local unit = ns.num(a.buyoutAmount) or ns.num(a.bidAmount) or 0
        listed = listed + unit * (ns.num(a.quantity) or 1)
      end
    end
  end
  return sold, n, incoming, incoming + listed
end

local function UpdateSoldLine()
  if not soldLine then return end
  local sold, total, incoming, all = OwnedSummary()
  if not sold or total == 0 then
    soldLine.text:SetText("")
    return
  end
  soldLine.sum = { sold = sold, total = total, incoming = incoming, unsold = all - incoming, all = all }
  soldLine.text:SetText(string.format("%d/%d    |cff33ff33%s|r    |cffff5555%s|r    |cffffffff%s|r",
    sold, total, ns.Money(incoming), ns.Money(all - incoming), ns.Money(all)))
  -- As wide as the text, so the hover area doesn't reach over anything else on the bar.
  soldLine:SetWidth(math.max(20, (soldLine.text:GetStringWidth() or 0) + 4))
end

local function ShowSoldTip(self)
  local m = self.sum
  if not m then return end
  GameTooltip:SetOwner(self, "ANCHOR_TOP")
  GameTooltip:AddLine("Your auctions (Ironvault)")
  GameTooltip:AddDoubleLine(string.format("Sold (%d)", m.sold), ns.Money(m.incoming), 0.2, 1, 0.2, 0.2, 1, 0.2)
  GameTooltip:AddDoubleLine(string.format("Unsold (%d)", m.total - m.sold), ns.Money(m.unsold), 1, 0.33, 0.33, 1, 0.33, 0.33)
  GameTooltip:AddDoubleLine(string.format("Total (%d)", m.total), ns.Money(m.all), 1, 1, 1, 1, 1, 1)
  GameTooltip:AddLine("Before the 5% auction house cut. Unsold at your buyout prices.", 0.6, 0.6, 0.6, true)
  GameTooltip:Show()
end

local function MakeSoldLine()
  local tab = AuctionHouseFrame and AuctionHouseFrame.AuctionsFrame
  if soldLine or not tab then return end
  soldLine = CreateFrame("Frame", nil, tab)
  soldLine:SetSize(560, 20)
  local cancel = tab.CancelAuctionButton
  if cancel then
    soldLine:SetPoint("RIGHT", cancel, "LEFT", -12, 0)
  else
    soldLine:SetPoint("BOTTOMRIGHT", tab, "BOTTOMRIGHT", -200, 4)
  end
  soldLine.text = soldLine:CreateFontString(nil, "OVERLAY", "GameFontHighlight")
  soldLine.text:SetPoint("RIGHT")
  soldLine.text:SetJustifyH("RIGHT")
  soldLine:SetScript("OnShow", function() ns.Safe("tabs:sold line", UpdateSoldLine) end)
  soldLine:EnableMouse(true)
  soldLine:SetScript("OnEnter", function(self) ns.Safe("tabs:sold tip", ShowSoldTip, self) end)
  soldLine:SetScript("OnLeave", function() GameTooltip:Hide() end)
  UpdateSoldLine()
end

if ns.AH and ns.AH.Subscribe then
  ns.AH.Subscribe("owned", function() ns.Safe("tabs:sold line", UpdateSoldLine) end)
end

local watcher   -- our own frame inside AuctionHouseFrame: its OnShow runs whenever the AH is shown

local function OnOpen()
  if not Setup() then return end
  ns.Safe("tabs:sold line", MakeSoldLine)
  if not watcher then
    watcher = CreateFrame("Frame", nil, AuctionHouseFrame)
    watcher:SetSize(1, 1)
    watcher:SetPoint("TOPLEFT")
    watcher:SetScript("OnShow", function() ns.Safe("tabs:default", ApplyDefault) end)
  end
  ApplyDefault()
end

ns.On("PLAYER_INTERACTION_MANAGER_FRAME_SHOW", function(_, kind)
  local E = Enum and Enum.PlayerInteractionType
  if E and ns.plain(kind) == E.Auctioneer then OnOpen() end
end)
ns.On("AUCTION_HOUSE_SHOW", function() OnOpen() end)

if ns.OnSettingChanged then
  ns.OnSettingChanged("small_tabs", function()
    for _, def in ipairs(defs) do ApplySize(def) end
  end)
end
