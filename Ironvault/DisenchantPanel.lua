--[[
Ironvault - DisenchantPanel.lua

The Disenchant window (docs/auction-ui-contracts.md section 10.4). Opened with /ironvault de (or /iv de)
or the button in the settings panel; nothing opens it on its own. It lists the green, blue and purple
weapons and armour in your bags (Disenchant.lua decides what counts), those whose best use is Disenchant
first, each with its disenchant value and "Best" verdict. Click a row to choose an item; the big
Disenchant button then disenchants the chosen item, one cast per click. Skip hides an item for this
session, Never for good (IronvaultDB.de.ignore[itemID] = true; "Reset Never" undoes it).

SAFETY (Blizzard's terms come first; docs/addon-format.md section 1, Core.lua):
  * The Disenchant button is a SecureActionButtonTemplate button: type "spell", spell Disenchant (13262),
    target-bag/target-slot of the chosen item. Blizzard's own secure code casts on the player's click.
    Ironvault's code never calls a cast, target or use function (tests/test_addon_lua.py bans them).
    One click, one cast.
  * Nothing is queued, repeated or timed. After a cast's loot is read the next item is only CHOSEN
    (shown, and set on the button); disenchanting it takes another click.
  * The button's attributes change only out of combat (selection, bag changes, PLAYER_REGEN_ENABLED, and
    its PreClick, which re-checks that the chosen slot still holds the chosen item and otherwise clears
    the action). When combat starts the button is disabled and its action cleared. The window holds a
    protected button, so it can't be opened, closed or moved in combat.
  * The button does nothing while a merchant, mailbox, trade, bank or auction house window is open: the
    secure code targets the item through C_Container.UseContainerItem, which Events.lua's post-hook would
    record as a sale at a merchant, and those windows give a bag-item use other meanings.
  * The list refreshes on BAG_UPDATE_DELAYED only (no timers, no OnUpdate). Messages go to the window's
    status line, never to chat.
  * The addon's only slash command: /ironvault (or /iv). "de" opens or closes this window, anything else
    opens the settings. Globals: SLASH_IRONVAULT1, SLASH_IRONVAULT2 and SlashCmdList["IRONVAULT"].

Values are Blizzard API auction data (and your own scans) run through an assumed disenchant table unless a
band's label says the figures are yours; the window says so.
]]

local _, ns = ...
ns.loaded["DisenchantPanel.lua"] = true

local DISENCHANT = 13262
local WIDTH, HEIGHT = 470, 460
local ROW_H = 20

local floor, min = math.floor, math.min

local GOLD = { 1, 0.82, 0 }
local GREY = { 0.65, 0.65, 0.65 }
local GOOD = { 0.3, 1, 0.3 }

-- Windows in which a bag item click means something else (see SAFETY).
local BLOCKING = {
  { "merchant", "a merchant" }, { "mail", "the mailbox" }, { "trade", "the trade window" },
  { "bank", "the bank" }, { "auction", "the auction house" },
}

local win, list, button, skipBtn, neverBtn, resetBtn, statusText
local chosenIcon, chosenName, chosenInfo
local rows = {}
local selected          -- the chosen entry (from ns.DisenchantableBagItems), or nil
local selIndex = 1      -- its place in the list, to choose the item that takes its place
local skipped = {}      -- "bag:slot:link" -> true, this session only

---------------------------------------------------------------------------------------------------
-- Helpers
---------------------------------------------------------------------------------------------------

local function InCombat()
  return InCombatLockdown and InCombatLockdown() and true or false
end

local function State()
  local db = ns.db
  if type(db) ~= "table" then return { ignore = {} } end
  if type(db.de) ~= "table" then db.de = {} end
  if type(db.de.ignore) ~= "table" then db.de.ignore = {} end
  return db.de
end

local function Known()
  local checks = {
    IsPlayerSpell,
    C_SpellBook and C_SpellBook.IsSpellKnown,
    IsSpellKnown,
  }
  for i = 1, 3 do
    local fn = checks[i]
    if type(fn) == "function" then
      local ok, v = pcall(fn, DISENCHANT)
      if ok and v == true then return true end
    end
  end
  return false
end

local function Blocked()
  for _, b in ipairs(BLOCKING) do
    if ns.IsOpen and ns.IsOpen(b[1]) then return b[2] end
  end
  return nil
end

local function QualityColour(q)
  if q and C_Item and C_Item.GetItemQualityColor then
    local ok, r, g, b = pcall(C_Item.GetItemQualityColor, q)
    if ok and r then return r, g, b end
  end
  if q == 4 then return 0.64, 0.21, 0.93 end
  if q == 3 then return 0, 0.44, 0.87 end
  return 0.12, 1, 0
end

local function SetStatus(text, colour)
  if not statusText then return end
  colour = colour or GREY
  statusText:SetTextColor(colour[1], colour[2], colour[3])
  statusText:SetText(text or "")
end

local function SkipKey(e)
  return e.key .. ":" .. tostring(e.link or e.id)
end

local function Same(a, b)
  return a and b and a.key == b.key and a.link == b.link
end

local function IgnoreCount()
  local n = 0
  for _ in pairs(State().ignore) do n = n + 1 end
  return n
end

---------------------------------------------------------------------------------------------------
-- The list
---------------------------------------------------------------------------------------------------

local function BuildRows()
  local out = {}
  if not ns.DisenchantableBagItems then return out end
  local ignore = State().ignore
  for _, e in ipairs(ns.DisenchantableBagItems()) do
    if not ignore[e.id] and not skipped[SkipKey(e)] then
      if ns.BestWay then e.best, e.bestValue, e.de = ns.BestWay(e.id, e.link) end
      local fig = ns.DisenchantFigures and ns.DisenchantFigures(e.link or e.id) or nil
      e.deLabel = fig and fig.label or nil
      out[#out + 1] = e
    end
  end
  table.sort(out, function(a, b)
    local ad, bd = a.best == "Disenchant", b.best == "Disenchant"
    if ad ~= bd then return ad end
    local av, bv = a.de or -1, b.de or -1
    if av ~= bv then return av > bv end
    if a.name ~= b.name then return tostring(a.name) < tostring(b.name) end
    return a.key < b.key
  end)
  return out
end

-- Can the chosen item be disenchanted with a click now? entry, or nil and why not.
local function Ready()
  if not Known() then return nil, "This character doesn't know Disenchant." end
  if InCombat() then return nil, "In combat: Disenchant is off until combat ends." end
  if not selected then return nil, "Choose an item in the list." end
  local now = ns.DisenchantableAt and ns.DisenchantableAt(selected.bag, selected.slot)
  if not Same(now, selected) then return nil, "The chosen item moved. Choose it again." end
  local blocking = Blocked()
  if blocking then return nil, "Close " .. blocking .. " first: there a bag item click can sell or move it." end
  return selected
end

-- The secure button's action: the chosen item when it is ready, else none. Out of combat only.
local function ApplyAttributes()
  if not button or InCombat() then return end
  local e = Ready()
  if e then
    button:SetAttribute("type", "spell")
    button:SetAttribute("spell", DISENCHANT)
    button:SetAttribute("target-bag", e.bag)
    button:SetAttribute("target-slot", e.slot)
  else
    button:SetAttribute("type", nil)
    button:SetAttribute("spell", nil)
    button:SetAttribute("target-bag", nil)
    button:SetAttribute("target-slot", nil)
  end
end

local function ShowChosen()
  if not chosenName then return end
  local e = selected
  if not e then
    chosenIcon:Hide()
    chosenName:SetText("Nothing chosen")
    chosenName:SetTextColor(GREY[1], GREY[2], GREY[3])
    chosenInfo:SetText(#rows == 0 and "No green, blue or purple weapons or armour in your bags." or "")
    return
  end
  if e.facts.icon then
    chosenIcon:SetTexture(e.facts.icon)
    chosenIcon:Show()
  else
    chosenIcon:Hide()
  end
  chosenName:SetText(e.name or ("item " .. e.id))
  chosenName:SetTextColor(QualityColour(e.facts.q))
  local bits = { "Item level " .. tostring(e.facts.ilvl or "?") }
  if e.de then
    bits[#bits + 1] = (e.deLabel or "Disenchant (assumed)") .. " ~" .. ns.Money(e.de)
  else
    bits[#bits + 1] = "Disenchant value unknown"
  end
  if e.best then bits[#bits + 1] = "Best: " .. e.best .. " " .. ns.Money(e.bestValue or 0) end
  chosenInfo:SetText(table.concat(bits, "   "))
end

local function UpdateButtons()
  if not button then return end
  local known = Known()
  if not InCombat() then
    button:SetShown(known)
    button:SetEnabled(known and selected ~= nil)
  end
  skipBtn:SetEnabled(selected ~= nil)
  neverBtn:SetEnabled(selected ~= nil)
  local n = IgnoreCount()
  resetBtn:SetText("Reset Never (" .. n .. ")")
  resetBtn:SetEnabled(n > 0)
end

-- Choose an entry (selection only: it sets what the next click on the button disenchants).
local function Choose(e)
  selected = e
  if e then
    for i, r in ipairs(rows) do
      if r == e then selIndex = i end
    end
  end
  ApplyAttributes()
  ShowChosen()
  if list then list:Refresh() end
  UpdateButtons()
end

-- Re-reads the bags. The chosen item stays chosen while its slot still holds it; otherwise the item that
-- took its place in the list is chosen.
local function Refresh()
  if not win or not win:IsShown() then return end
  rows = BuildRows()
  list:SetData(rows, true)
  local keep
  for _, r in ipairs(rows) do
    if Same(r, selected) then keep = r end
  end
  if not keep and #rows > 0 then keep = rows[min(selIndex, #rows)] end
  Choose(keep)
  if not Known() then
    SetStatus("This character doesn't know Disenchant.", GOLD)
  end
end

---------------------------------------------------------------------------------------------------
-- The window
---------------------------------------------------------------------------------------------------

local function SavePos()
  local point, _, relPoint, x, y = win:GetPoint(1)
  if point then State().pos = { point = point, rel = relPoint, x = floor(x + 0.5), y = floor(y + 0.5) } end
end

local function RestorePos()
  local p = State().pos
  win:ClearAllPoints()
  if type(p) == "table" and type(p.point) == "string" and tonumber(p.x) and tonumber(p.y) then
    win:SetPoint(p.point, UIParent, p.rel or p.point, p.x, p.y)
  else
    win:SetPoint("CENTER", UIParent, "CENTER", 0, 60)
  end
end

local function OnRowClick(row, mouseButton)
  if mouseButton ~= "LeftButton" then return end
  Choose(row)
  SetStatus("")
end

local function Skip()
  if not selected then return end
  skipped[SkipKey(selected)] = true
  SetStatus("Skipped " .. tostring(selected.name) .. " until you log out or /reload.")
  Refresh()
end

local function Never()
  if not selected then return end
  State().ignore[selected.id] = true
  SetStatus(tostring(selected.name) .. " won't be listed again (Reset Never undoes it).")
  Refresh()
end

local function ResetNever()
  State().ignore = {}
  SetStatus("Items marked Never are listed again.")
  Refresh()
end

local function MakeSecureButton(parent)
  local b = CreateFrame("Button", nil, parent, "SecureActionButtonTemplate")
  b:SetSize(170, 30)
  local function Tex(set, get, file, mode)
    if mode then set(b, file, mode) else set(b, file) end
    local t = get(b)
    if t then t:SetTexCoord(0, 0.625, 0, 0.6875) end
  end
  Tex(b.SetNormalTexture, b.GetNormalTexture, "Interface\\Buttons\\UI-Panel-Button-Up")
  Tex(b.SetPushedTexture, b.GetPushedTexture, "Interface\\Buttons\\UI-Panel-Button-Down")
  Tex(b.SetDisabledTexture, b.GetDisabledTexture, "Interface\\Buttons\\UI-Panel-Button-Disabled")
  Tex(b.SetHighlightTexture, b.GetHighlightTexture, "Interface\\Buttons\\UI-Panel-Button-Highlight", "ADD")
  if GameFontNormalLarge then b:SetNormalFontObject(GameFontNormalLarge) end
  if GameFontHighlightLarge then b:SetHighlightFontObject(GameFontHighlightLarge) end
  if GameFontDisableLarge then b:SetDisabledFontObject(GameFontDisableLarge) end
  b:SetText("Disenchant")
  -- This client's secure buttons act on key down or key up (the ActionButtonUseKeyDown setting); with
  -- both registered the secure code still acts once per press.
  b:RegisterForClicks("LeftButtonUp", "LeftButtonDown")
  b:SetAttribute("unit", "none")   -- never the current target
  b:SetAttribute("type", nil)      -- no action until an item is chosen

  -- Runs before Blizzard's secure click handler. Out of combat it re-checks the choice and sets or clears
  -- the action, and tells Disenchant.lua which item this click is for (to record the result).
  b:SetScript("PreClick", function()
    ns.Safe("de:preclick", function()
      if InCombat() then return end
      local e, why = Ready()
      ApplyAttributes()
      if e then
        if ns.DisenchantArm then ns.DisenchantArm(e) end
        SetStatus("Disenchanting " .. tostring(e.name) .. "...")
      else
        SetStatus(why, GOLD)
      end
    end)
  end)
  b:SetScript("OnEnter", function(self)
    if selected and selected.link then
      GameTooltip:SetOwner(self, "ANCHOR_RIGHT")
      if pcall(GameTooltip.SetHyperlink, GameTooltip, selected.link) then GameTooltip:Show() else GameTooltip:Hide() end
    end
  end)
  b:SetScript("OnLeave", function(self)
    if GameTooltip:GetOwner() == self then GameTooltip:Hide() end
  end)
  return b
end

local function Build()
  local UI = ns.UI
  win = UI.Panel(UIParent)
  win:SetSize(WIDTH, HEIGHT)
  win:SetFrameStrata("DIALOG")
  win:SetClampedToScreen(true)
  win:SetMovable(true)
  win:EnableMouse(true)
  win:RegisterForDrag("LeftButton")
  win:SetScript("OnDragStart", function(self)
    if not InCombat() then self:StartMoving() end
  end)
  win:SetScript("OnDragStop", function(self)
    self:StopMovingOrSizing()
    ns.Safe("de:savepos", SavePos)
  end)
  RestorePos()
  win:Hide()

  local title = UI.Text(win, "large")
  title:SetPoint("TOPLEFT", win, "TOPLEFT", 14, -12)
  title:SetText("Ironvault: Disenchant")

  local close = CreateFrame("Button", nil, win, "UIPanelCloseButton")
  close:SetPoint("TOPRIGHT", win, "TOPRIGHT", -2, -2)
  close:SetScript("OnClick", function() ns.Safe("de:close", ns.CloseDisenchant) end)

  chosenIcon = win:CreateTexture(nil, "ARTWORK")
  chosenIcon:SetSize(36, 36)
  chosenIcon:SetPoint("TOPLEFT", win, "TOPLEFT", 14, -42)
  chosenName = UI.Text(win, "normal")
  chosenName:SetPoint("TOPLEFT", win, "TOPLEFT", 58, -44)
  chosenName:SetWidth(WIDTH - 72)
  chosenName:SetWordWrap(false)
  chosenInfo = UI.Text(win, "small", GREY)
  chosenInfo:SetPoint("TOPLEFT", chosenName, "BOTTOMLEFT", 0, -5)
  chosenInfo:SetWidth(WIDTH - 72)
  chosenInfo:SetWordWrap(false)

  local columns = {
    { key = "name", title = "Item", width = 220,
      icon = function(d) return d.facts.icon end,
      text = function(d)
        local r, g, b = QualityColour(d.facts.q)
        return d.name or ("item " .. d.id), r, g, b
      end },
    { key = "ilvl", title = "ilvl", width = 40, align = "RIGHT",
      text = function(d) return tostring(d.facts.ilvl or "?") end },
    { key = "de", title = "Disenchant", width = 95, align = "RIGHT",
      text = function(d)
        if d.de then return ns.Money(d.de) end
        return "?", GREY[1], GREY[2], GREY[3]
      end },
    { key = "best", title = "Best", width = 80,
      text = function(d)
        if d.best == "Disenchant" then return "Disenchant", GOOD[1], GOOD[2], GOOD[3] end
        return d.best or "?", GREY[1], GREY[2], GREY[3]
      end },
  }
  list = UI.List(win, columns, ROW_H, OnRowClick)
  list.frame:SetPoint("TOPLEFT", win, "TOPLEFT", 8, -92)
  list.frame:SetPoint("BOTTOMRIGHT", win, "BOTTOMRIGHT", -8, 104)
  list:SetEmptyText("Nothing to disenchant in your bags.")
  list:SetHighlight(function(d) return Same(d, selected) end)

  button = MakeSecureButton(win)
  button:SetPoint("BOTTOMLEFT", win, "BOTTOMLEFT", 14, 62)
  skipBtn = UI.Button(win, "Skip", 70, Skip)
  skipBtn:SetPoint("LEFT", button, "RIGHT", 10, 0)
  neverBtn = UI.Button(win, "Never", 70, Never)
  neverBtn:SetPoint("LEFT", skipBtn, "RIGHT", 6, 0)
  resetBtn = UI.Button(win, "Reset Never (0)", 120, ResetNever)
  resetBtn:SetPoint("LEFT", neverBtn, "RIGHT", 6, 0)

  statusText = UI.Text(win, "small", GREY)
  statusText:SetPoint("BOTTOMLEFT", win, "BOTTOMLEFT", 14, 38)
  statusText:SetWidth(WIDTH - 28)
  statusText:SetWordWrap(true)

  local credit = UI.Text(win, "small", GREY)
  credit:SetPoint("BOTTOMLEFT", win, "BOTTOMLEFT", 14, 10)
  credit:SetWidth(WIDTH - 28)
  credit:SetText("Values: Blizzard API auction data (and your own scans) through the disenchant table, "
    .. "assumed unless marked \"from N of yours\". One click, one Disenchant.")

  win:SetScript("OnShow", function() ns.Safe("de:show", Refresh) end)
end

-- Opens the window (from a click or the slash command). Returns true when it is shown.
function ns.OpenDisenchant()
  if not (ns.UI and ns.Setting and ns.Setting("de_window")) then return false end   -- UI.lua or Settings.lua missing: off
  if InCombat() then
    if win and win:IsShown() then SetStatus("In combat: Disenchant is off until combat ends.", GOLD) end
    return false
  end
  if not win then Build() end
  if win:IsShown() then
    Refresh()
  else
    win:Show()     -- OnShow refreshes
  end
  return true
end

function ns.CloseDisenchant()
  if not win or not win:IsShown() then return end
  if InCombat() then
    SetStatus("The window can't be closed in combat (it holds a protected button).", GOLD)
    return
  end
  win:Hide()
end

---------------------------------------------------------------------------------------------------
-- Events (all only update this window; none of them acts)
---------------------------------------------------------------------------------------------------

local function Shown()
  return win and win:IsShown()
end

ns.On("BAG_UPDATE_DELAYED", function()
  if Shown() then Refresh() end
end)

ns.On("PLAYER_REGEN_DISABLED", function()
  if not button then return end
  -- The last moment attributes may change: no action and a disabled button for the whole fight.
  if not InCombat() then
    button:SetAttribute("type", nil)
    button:SetEnabled(false)
  end
  if Shown() then SetStatus("In combat: Disenchant is off until combat ends.", GOLD) end
end)

ns.On("PLAYER_REGEN_ENABLED", function()
  if not button then return end
  ApplyAttributes()
  UpdateButtons()
  if Shown() then
    SetStatus("")
    Refresh()
  end
end)

ns.On("SPELLS_CHANGED", function()
  if Shown() and not InCombat() then Refresh() end
end)

-- Windows that block the button: re-check when one opens or closes (Core.lua tracks them first).
for _, e in ipairs({ "PLAYER_INTERACTION_MANAGER_FRAME_SHOW", "PLAYER_INTERACTION_MANAGER_FRAME_HIDE",
                     "MERCHANT_SHOW", "MERCHANT_CLOSED", "MAIL_SHOW", "MAIL_CLOSED", "TRADE_SHOW", "TRADE_CLOSED",
                     "BANKFRAME_OPENED", "BANKFRAME_CLOSED", "AUCTION_HOUSE_SHOW", "AUCTION_HOUSE_CLOSED" }) do
  ns.On(e, function()
    if Shown() then ApplyAttributes() end
  end)
end

local function CastStopped(_, unit, _, spellID)
  if ns.plain(unit) ~= "player" or ns.num(spellID) ~= DISENCHANT or not Shown() then return end
  SetStatus("Disenchant didn't finish (moved, interrupted, or not possible on that item).", GOLD)
end
ns.On("UNIT_SPELLCAST_INTERRUPTED", CastStopped, "player")

-- Disenchant.lua calls this once a Disenchant cast's loot was read: say what it gave and choose the next
-- item. Selection only; the next disenchant takes another click.
function ns.OnDisenchantLoot(c)
  if not Shown() then return end
  local got = {}
  for _, o in ipairs(c.out or {}) do
    local name = ns.DisenchantMaterialName and ns.DisenchantMaterialName(o.id) or ("item " .. o.id)
    got[#got + 1] = o.count .. " " .. name
  end
  local what = c.input and c.input.name or "an item"
  SetStatus("Disenchanted " .. tostring(what) .. ": " .. table.concat(got, ", ") .. ".", GOOD)
  if InCombat() then return end
  rows = BuildRows()
  list:SetData(rows, true)
  local was = selected
  local done = c.input and c.input.bag and was and was.bag == c.input.bag and was.slot == c.input.slot
  for i, r in ipairs(rows) do
    if Same(r, was) then
      if done then
        -- the disenchanted item is still listed until the bags update: choose the one after it
        selIndex = i
        Choose(rows[i + 1] or rows[i - 1])
      else
        Choose(r)
      end
      return
    end
  end
  Choose(#rows > 0 and rows[min(selIndex, #rows)] or nil)
end

-- Turning the window off closes it.
if ns.OnSettingChanged then
  ns.OnSettingChanged("de_window", function(v)
    if not v then ns.CloseDisenchant() end
  end)
end

---------------------------------------------------------------------------------------------------
-- Slash command: /ironvault de (or /iv de) opens or closes this window, /iv room the Make room window
-- (Rooms.lua); anything else opens the settings.
---------------------------------------------------------------------------------------------------

local function OnSlash(msg)
  local cmd = (type(msg) == "string" and msg or ""):lower():match("^%s*(%S*)") or ""
  if cmd == "room" then
    -- Make room (Rooms.lua, 2.2.0): no protected buttons, so it opens and closes in combat too.
    if ns.ToggleMakeRoom then ns.ToggleMakeRoom() end
    return
  end
  if InCombat() then
    if Shown() then SetStatus("In combat: windows open and close after combat.", GOLD) end
    return
  end
  if cmd == "de" or cmd == "disenchant" then
    if Shown() then
      ns.CloseDisenchant()
    elseif not ns.OpenDisenchant() and ns.OpenSettings then
      ns.OpenSettings()   -- the window is switched off: show where to switch it on
    end
  elseif ns.OpenSettings then
    ns.OpenSettings()
  end
end

SLASH_IRONVAULT1 = "/ironvault"
SLASH_IRONVAULT2 = "/iv"
SlashCmdList["IRONVAULT"] = function(msg) ns.Safe("slash", OnSlash, msg) end
