--[[
Ironvault - Settings.lua

The player's switches for Ironvault's features, saved in IronvaultDB.settings (shared by all characters),
and the settings panel under Options > AddOns > Ironvault.

  ns.Setting(key)               the saved value, or the default below
  ns.SetSetting(key, value)     saves it (nil goes back to the default) and tells the listeners
  ns.OnSettingChanged(key, fn)  fn(value) runs after the value changed
  ns.OpenSettings()             opens the panel (call it from a click)
  ns.SettingsButton(parent)     a small "Settings" button that opens the panel

SAFETY: within the rules in Core.lua. The panel is the addon's own frame, registered with the game's
Settings API (Settings.RegisterCanvasLayoutCategory + Settings.RegisterAddOnCategory) like other Forever
addons do, and built from UI.lua's plain widgets. It changes nothing in the game.
UI.lua loads after this file, so the panel is built the first time it is shown.
2.4.0: the panel also shows "Restart WoW to finish the Ironvault update" while files of an update haven't
loaded (ns.missing, Core.lua), and what changed in recent versions (ns.CHANGES, Changes.lua). Both are
plain font strings, so they show even when UI.lua itself didn't load; the rest of the panel needs UI.lua.
]]

local addonName, ns = ...
ns.loaded["Settings.lua"] = true

local floor = math.floor

local DEFAULTS = {
  tooltip_prices = true,          -- the existing AH price lines on tooltips
  tooltip_vendor_sell = true,     -- unused since 2.0.1 (the game shows its own Sell Price)
  tooltip_best = true,            -- "Best: Auction / Disenchant / Vendor" advice on the tooltip header
  tooltip_disenchant = true,      -- expected disenchant value line
  tooltip_hide_sell = true,       -- 2.2.0: hide the game's own "Sell Price" line (Ironvault's Vendor line shows it)
  crafting_text = true,           -- the profession window's cost and profit line
  sell_tab = true,                -- the Ironvault Sell tab (next time the AH opens)
  shop_tab = true,                -- the Ironvault Shop tab (next time the AH opens)
  full_scan = true,               -- the Full scan button
  default_tab = "blizzard",       -- "blizzard" | "sell" | "shop": selected when the AH opens
  small_tabs = false,             -- narrower buttons for Ironvault's tabs
  sell_next_after_post = true,    -- select the next bag-panel item after posting
  sell_warn_below_vendor = false, -- confirm before posting under what a merchant pays
  sell_duration = 2,              -- 1 = 2h, 2 = 8h, 3 = 24h
  sell_qty_commodity = "all",     -- "all" | "stack"
  sell_qty_item = 1,              -- identical non-commodity items posted at once
  history_panel = true,           -- price history panel on the Sell tab
  shop_history_columns = true,    -- median and % columns in Shop results
  de_window = true,               -- the Disenchant window (/ironvault de and the button below)
  tooltip_uses = true,            -- 2.2.0: item uses and the "Keep: ..." verdict on tooltips (Verdict.lua)
  bag_marks = true,               -- 2.2.0: Keep/Toss/junk outlines on bag slots (BagMarks.lua)
  make_room = true,               -- 2.2.0: Make room window, also shown at a merchant when bags are nearly full
  loot_room = true,               -- 2.2.0: Loot room card when a looted item won't fit
  uses_other_account = false,     -- 2.4.0: item uses on tooltips also name the other account's characters
  auto_sell_junk = true,          -- 2.5.0: sell grey items when a merchant opens (AutoMerchant.lua)
  auto_repair = true,             -- 2.5.0: repair with your own gold when a merchant opens (AutoMerchant.lua)
  buy_amount = true,              -- shift-click at a merchant opens Ironvault's amount box (BuyAmount.lua)
  mail_names = true,              -- the mail To: box suggests only known names (MailNames.lua)
  rank_bars = true,               -- a newly learned spell rank replaces the old one on the bars (RankBars.lua)
}
ns.SETTING_DEFAULTS = DEFAULTS

local listeners = {}   -- key -> { fn, ... }

local function Store()
  local db = ns.db
  if db and type(db.settings) == "table" then return db.settings end
  return nil
end

function ns.Setting(key)
  local s = Store()
  if s then
    local v = s[key]
    if v ~= nil then return v end
  end
  return DEFAULTS[key]
end

function ns.SetSetting(key, value)
  local s = Store()
  if not s or key == nil then return end
  local default = DEFAULTS[key]
  if value ~= nil and default ~= nil and type(value) ~= type(default) then return end
  local old = ns.Setting(key)
  s[key] = value
  local new = ns.Setting(key)
  if new == old then return end
  local list = listeners[key]
  if list then
    for i = 1, #list do ns.Safe("setting:" .. tostring(key), list[i], new) end
  end
end

function ns.OnSettingChanged(key, fn)
  if type(fn) ~= "function" then return end
  local list = listeners[key]
  if not list then
    list = {}
    listeners[key] = list
  end
  list[#list + 1] = fn
end

---------------------------------------------------------------------------------------------------
-- The panel
---------------------------------------------------------------------------------------------------

local panel, category
local refreshers = {}

local GOLD = { 1, 0.82, 0 }
local GREY = { 0.7, 0.7, 0.7 }

local DURATIONS = {
  { value = 1, text = "2 hours" },
  { value = 2, text = "8 hours" },
  { value = 3, text = "24 hours" },
}
local TABS = {
  { value = "blizzard", text = "Blizzard's" },
  { value = "sell", text = "Ironvault Sell" },
  { value = "shop", text = "Ironvault Shop" },
}
local COMMODITY_QTY = {
  { value = "all", text = "All you carry" },
  { value = "stack", text = "One full stack" },
}

local LABEL_W = 290     -- widest checkbox label that stays inside its column (columns are 324 apart)

-- A column of controls laid out top to bottom.
local function Column(p, x, y)
  local UI = ns.UI
  local col = { x = x, y = y }

  function col:Header(text)
    local h = UI.Text(p, "normal", GOLD)
    h:SetPoint("TOPLEFT", p, "TOPLEFT", self.x, self.y)
    h:SetText(text)
    self.y = self.y - 22
  end

  function col:Note(text)
    local n = UI.Text(p, "small", GREY)
    n:SetPoint("TOPLEFT", p, "TOPLEFT", self.x + 4, self.y)
    n:SetWidth(280)
    n:SetText(text)
    self.y = self.y - (n:GetStringHeight() or 12) - 8
  end

  function col:Check(key, label)
    local cb = UI.Check(p, label,
      function() return ns.Setting(key) end,
      function(v) ns.SetSetting(key, v) end)
    cb:SetPoint("TOPLEFT", p, "TOPLEFT", self.x, self.y)
    refreshers[#refreshers + 1] = function() cb:Refresh() end
    local fs, extra = cb.label, 0
    if fs and (fs:GetStringWidth() or 0) > LABEL_W then
      -- Too long for the column: wrap it below the box's top edge, not into the next column.
      fs:ClearAllPoints()
      fs:SetPoint("TOPLEFT", cb, "TOPRIGHT", 2, -5)
      fs:SetWidth(LABEL_W)
      fs:SetWordWrap(true)
      cb:SetHitRectInsets(0, -(LABEL_W + 6), 0, 0)
      extra = math.max(0, (fs:GetStringHeight() or 14) - 14)
    end
    self.y = self.y - 26 - extra
  end

  function col:Choice(key, label, options)
    local l = UI.Text(p, "normal")
    l:SetPoint("TOPLEFT", p, "TOPLEFT", self.x + 4, self.y - 5)
    l:SetText(label)
    local c = UI.Choice(p, options, function(v) ns.SetSetting(key, v) end)
    c.frame:SetPoint("TOPLEFT", p, "TOPLEFT", self.x + 160, self.y)
    refreshers[#refreshers + 1] = function() c:SetValue(ns.Setting(key)) end
    self.y = self.y - 28
  end

  function col:Number(key, label, lo, hi)
    local l = UI.Text(p, "normal")
    l:SetPoint("TOPLEFT", p, "TOPLEFT", self.x + 4, self.y - 5)
    l:SetText(label)
    local e = UI.Edit(p, 50, function(text)
      local n = tonumber(text)
      if not n then return end
      n = floor(n)
      if n < lo then n = lo end
      if n > hi then n = hi end
      ns.SetSetting(key, n)
    end)
    e:SetNumeric(true)
    e:SetMaxLetters(3)
    e:SetPoint("TOPLEFT", p, "TOPLEFT", self.x + 166, self.y - 1)
    local function Refresh() e:SetText(tostring(ns.Setting(key))) end
    e:HookScript("OnEditFocusLost", Refresh)
    refreshers[#refreshers + 1] = Refresh
    self.y = self.y - 28
  end

  -- A button that runs fn on the player's click; enabled(fn) decides whether it can be clicked.
  function col:Button(label, width, fn, enabled)
    local b = UI.Button(p, label, width, fn)
    b:SetPoint("TOPLEFT", p, "TOPLEFT", self.x + 4, self.y)
    if type(enabled) == "function" then
      refreshers[#refreshers + 1] = function() b:SetEnabled(enabled() and true or false) end
    end
    self.y = self.y - 30
    return b
  end

  return col
end

-- A plain font string (no UI.lua needed).
local function Plain(p, font, colour)
  local t = p:CreateFontString(nil, "OVERLAY", font)
  t:SetJustifyH("LEFT")
  if colour then t:SetTextColor(colour[1], colour[2], colour[3]) end
  return t
end

-- "Restart WoW ..." at the top right while files of an update haven't loaded (Core.lua).
local function RestartNotice(p)
  if not ns.missing then return end
  local t = Plain(p, "GameFontHighlight", { 1, 0.6, 0.2 })
  t:SetPoint("TOPLEFT", p, "TOPLEFT", 370, -16)
  t:SetWidth(280)
  t:SetText(tostring(ns.RESTART_TEXT) .. ".")
  local n = Plain(p, "GameFontHighlightSmall", GREY)
  n:SetPoint("TOPLEFT", t, "BOTTOMLEFT", 0, -4)
  n:SetWidth(280)
  n:SetText("The game loads new files only when it starts.")
end

-- ns.CHANGES (Changes.lua), newest first, from (x, y) down: as many versions as fit above bottom (a
-- negative offset from the panel's top). A version that doesn't fit whole is left out. Returns where it ended.
local function WhatChanged(p, x, y, bottom)
  if type(ns.CHANGES) ~= "table" or type(ns.CHANGES[1]) ~= "table" then return y end
  local h = Plain(p, "GameFontHighlight", GOLD)
  h:SetPoint("TOPLEFT", p, "TOPLEFT", x, y)
  h:SetText("What changed")
  y = y - 22
  for i, entry in ipairs(ns.CHANGES) do
    local top = y
    if type(entry) ~= "table" or type(entry.lines) ~= "table" then break end
    local made = {}
    local v = Plain(p, "GameFontNormalSmall", GOLD)
    v:SetPoint("TOPLEFT", p, "TOPLEFT", x + 4, y)
    v:SetText(tostring(entry.version or "?") .. (entry.date and ("  (" .. tostring(entry.date) .. ")") or ""))
    made[#made + 1] = v
    y = y - 16
    for _, line in ipairs(entry.lines) do
      local t = Plain(p, "GameFontHighlightSmall")
      t:SetPoint("TOPLEFT", p, "TOPLEFT", x + 4, y)
      t:SetWidth(280)
      t:SetText("- " .. tostring(line))
      made[#made + 1] = t
      y = y - (t:GetStringHeight() or 12) - 4
    end
    if i > 1 and bottom and y < bottom then        -- the newest always shows; older ones only whole
      for _, f in ipairs(made) do f:Hide() end
      return top
    end
    y = y - 6
  end
  return y
end

-- Fills the panel. Returns the lowest point used (a negative offset), or nil.
local function Build(p)
  local UI = ns.UI
  local title = Plain(p, "GameFontNormalLarge")
  title:SetPoint("TOPLEFT", p, "TOPLEFT", 16, -16)
  title:SetText("Ironvault")
  local sub = Plain(p, "GameFontHighlightSmall", GREY)
  sub:SetPoint("TOPLEFT", title, "BOTTOMLEFT", 0, -6)
  sub:SetText("Version " .. tostring(ns.VERSION) .. ". These settings are shared by all your characters.")
  RestartNotice(p)
  if not UI then                      -- UI.lua didn't load: only the notice and what changed
    WhatChanged(p, 16, -64, nil)
    return
  end

  local left = Column(p, 16, -64)
  left:Header("Tooltips")
  left:Check("tooltip_prices", "Auction prices on item tooltips")
  left:Check("tooltip_best", "Best way to sell (auction, disenchant or vendor)")
  left:Check("tooltip_disenchant", "Disenchant value (assumed table)")
  left:Check("tooltip_hide_sell", "Show Vendor instead of the game's Sell Price")
  left:Check("crafting_text", "Craft cost and profit (professions)")
  left:Check("tooltip_uses", "Item uses and Keep verdict (quests, professions)")
  left:Check("uses_other_account", "Item uses: other account's characters too")
  left:Note("Auction prices are Blizzard API auction data, plus your own full scans.")
  left.y = left.y - 10
  left:Header("General")
  left:Check("full_scan", "Show the Full scan button")
  left:Choice("default_tab", "Tab when the AH opens", TABS)
  left:Check("small_tabs", "Narrow Ironvault tab buttons")
  left:Note("Showing or hiding a tab takes effect the next time you open the auction house. "
    .. "A tab hidden after it was shown leaves a gap until /reload.")
  left.y = left.y - 10
  left:Header("Bags")
  left:Check("bag_marks", "Keep and Toss outlines on bag slots")
  left:Check("make_room", "Make room window (also at merchants)")
  left:Check("loot_room", "Loot room help when loot won't fit")
  local room = left:Button("Open Make room", 200, function()
    local R = ns.Rooms
    if R and R.OpenMakeRoom then R.OpenMakeRoom() end
  end, function() return ns.Setting("make_room") and ns.Rooms ~= nil and ns.Rooms.OpenMakeRoom ~= nil end)
  ns.OnSettingChanged("make_room", function(v)
    room:SetEnabled((v and ns.Rooms ~= nil and ns.Rooms.OpenMakeRoom ~= nil) and true or false)
  end)
  left:Note("Right-click an item in the Make room window to mark it Keep or Toss. Selling and deleting happen only on your "
    .. "click, one stack per click; deleting asks you to confirm.")
  left.y = left.y - 10
  left:Header("Item details")
  local IT = ns.ItemText
  local read = left:Button("Read item details", 200, function()
    if IT then IT.Start() end
  end, function() return IT ~= nil and IT.CanStart() end)
  local state = UI.Text(p, "small")
  state:SetPoint("TOPLEFT", p, "TOPLEFT", left.x + 4, left.y)
  state:SetWidth(280)
  state:SetHeight(26)
  state:SetJustifyV("TOP")
  left.y = left.y - 30
  local function ShowState(text)
    state:SetText(text)
    read:SetEnabled(IT ~= nil and IT.CanStart())
  end
  if IT then
    IT.OnChange(ShowState)
    refreshers[#refreshers + 1] = function() ShowState(IT.Status()) end
  end
  left:Note("Reads the game's tooltips for loot that Blizzard's website has no details of, so Ironvault's page "
    .. "can show its stats.")

  local right = Column(p, 340, -64)
  right:Header("Sell tab")
  right:Check("sell_tab", "Show the Ironvault Sell tab")
  right:Check("history_panel", "Price history panel")
  right:Check("sell_next_after_post", "Select the next item after posting")
  right:Check("sell_warn_below_vendor", "Confirm posts below the vendor price")
  right:Choice("sell_duration", "Default duration", DURATIONS)
  right:Choice("sell_qty_commodity", "Stackable items: post", COMMODITY_QTY)
  right:Number("sell_qty_item", "Other items: how many", 1, 100)
  right.y = right.y - 10
  right:Header("Shop tab")
  right:Check("shop_tab", "Show the Ironvault Shop tab")
  right:Check("shop_history_columns", "Median and % columns in results")
  right.y = right.y - 10
  right:Header("Disenchanting")
  right:Check("de_window", "Disenchant window (/ironvault de)")
  local open = right:Button("Open Disenchant window", 200, function()
    if ns.OpenDisenchant then ns.OpenDisenchant() end
  end, function() return ns.Setting("de_window") and ns.OpenDisenchant ~= nil end)
  ns.OnSettingChanged("de_window", function(v) open:SetEnabled(v and true or false) end)
  right:Note("Lists your green, blue and purple gear. Each click on its Disenchant button casts one "
    .. "Disenchant on the item you chose.")
  right.y = right.y - 10
  right:Header("Merchants")
  right:Check("auto_sell_junk", "Sell grey items when a merchant opens")
  right:Check("auto_repair", "Repair with your gold when a merchant opens")
  right:Check("buy_amount", "Shift-click an item to type how many to buy")
  right.y = right.y - 10
  right:Header("Mail and spells")
  right:Check("mail_names", "Mail: suggest only names you know")
  right:Check("rank_bars", "Put new spell ranks on your action bars")
  right:Note("Names you know: both accounts' characters and anyone you have mailed. Turning this off takes "
    .. "effect after /reload. A new rank replaces only your previous highest one.")
  right.y = right.y - 10
  local bottom = WhatChanged(p, right.x, right.y, math.min(left.y, -600)) or right.y
  return math.min(left.y, bottom)
end

local function Register()
  if panel then return end
  panel = CreateFrame("Frame")
  panel.name = "Ironvault"
  panel:Hide()
  local built = false
  panel:SetScript("OnShow", function(self)
    if not built then
      built = true
      ns.Safe("settings:build", function()
        -- More settings than fit: the page scrolls.
        local scroll = CreateFrame("ScrollFrame", nil, self, "UIPanelScrollFrameTemplate")
        scroll:SetPoint("TOPLEFT", self, "TOPLEFT", 0, -4)
        scroll:SetPoint("BOTTOMRIGHT", self, "BOTTOMRIGHT", -26, 4)
        local page = CreateFrame("Frame", nil, scroll)
        page:SetSize(660, 600)
        scroll:SetScrollChild(page)
        local bottom = Build(page)
        if bottom then page:SetHeight(16 - bottom) end
      end)
    end
    for i = 1, #refreshers do ns.Safe("settings:refresh", refreshers[i]) end
  end)
  if Settings and Settings.RegisterCanvasLayoutCategory and Settings.RegisterAddOnCategory then
    category = Settings.RegisterCanvasLayoutCategory(panel, "Ironvault")
    Settings.RegisterAddOnCategory(category)
  elseif InterfaceOptions_AddCategory then
    InterfaceOptions_AddCategory(panel)
  end
end

ns.On("PLAYER_LOGIN", function()
  Register()
end)

-- Opens the panel. Call it from a click.
function ns.OpenSettings()
  if not panel then Register() end
  if category and Settings and Settings.OpenToCategory then
    local id = category.GetID and category:GetID() or category.ID
    Settings.OpenToCategory(id)
  elseif InterfaceOptionsFrame_OpenToCategory then
    InterfaceOptionsFrame_OpenToCategory(panel)
  end
end

-- A small button that opens the panel, for the tabs.
function ns.SettingsButton(parent)
  if not ns.UI then return nil end
  return ns.UI.Button(parent, "Settings", 80, function() ns.OpenSettings() end)
end
