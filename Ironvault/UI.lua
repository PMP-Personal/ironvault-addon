--[[
Ironvault - UI.lua

Plain widgets for Ironvault's own windows (the auction house tabs and the settings panel). Everything
here is the addon's own frames: no UIDropDownMenu, no StaticPopup, no OnUpdate, nothing of Blizzard's is
changed. Click handlers run through ns.Safe, so a failure goes to IronvaultDB.errors.

  ns.UI.Button(parent, text, width, onClick) -> Button       onClick(self, mouseButton)
  ns.UI.Text(parent, size?, colour?) -> FontString           size "small" | "normal" | "large"; colour {r, g, b}
  ns.UI.Check(parent, label, getter, setter) -> CheckButton  cb:Refresh() re-reads the getter
  ns.UI.Edit(parent, width, onChange) -> EditBox             onChange(text) on the player's typing only
  ns.UI.MoneyInput(parent, onChange) -> obj                  obj:GetValue() copper | nil, obj:SetValue(copper | nil), obj.frame
  ns.UI.Choice(parent, options, onChange) -> obj             options {{value=, text=}}; obj:GetValue(), obj:SetValue(v),
                                                             obj:SetOptions(options), obj.frame
  ns.UI.List(parent, columns, rowHeight, onRowClick) -> obj  virtual list, mouse wheel and a scroll bar
     columns = {{key=, title=, width=, align="LEFT"|"RIGHT", text=function(row) return s, r, g, b end,
                 icon=function(row) return texture end?}}
     onRowClick(row, mouseButton, rowFrame) for left and right clicks
     obj:SetData(rows, keepScroll?), obj:Refresh(), obj:SetHighlight(fn(row) -> bool), obj:SetEmptyText(text), obj.frame
     rows show the item tooltip on hover when row.link is set
  ns.UI.Dialog(parent, title) -> obj                         a modal panel inside `parent` (not a StaticPopup)
     obj:Show(text, acceptText, onAccept, cancelText?, onCancel?), obj:Hide(), obj:SetText(text), obj:IsShown()
     onAccept runs from the accept button's click, so it may call an acting function. If the parent is
     hidden while the dialog is open, onCancel runs.
  ns.UI.Panel(parent) -> Frame                               a bordered sub-panel (BackdropTemplate)
]]

local addonName, ns = ...
ns.loaded["UI.lua"] = true

local UI = {}
ns.UI = UI

local floor, max = math.floor, math.max

local FONTS = {
  small = "GameFontHighlightSmall",
  normal = "GameFontHighlight",
  large = "GameFontNormalLarge",
}

local BACKDROP = {
  bgFile = "Interface\\Tooltips\\UI-Tooltip-Background",
  edgeFile = "Interface\\Tooltips\\UI-Tooltip-Border",
  tile = true, tileSize = 16, edgeSize = 14,
  insets = { left = 3, right = 3, top = 3, bottom = 3 },
}

local BACKDROP_TEMPLATE = BackdropTemplateMixin and "BackdropTemplate" or nil

-- Calls fn(...) through ns.Safe when fn is a function.
local function Call(where, fn, ...)
  if type(fn) ~= "function" then return end
  ns.Safe(where, fn, ...)
end

local function SetColour(fs, colour)
  if type(colour) == "table" then
    fs:SetTextColor(colour[1] or colour.r or 1, colour[2] or colour.g or 1, colour[3] or colour.b or 1)
  end
end

---------------------------------------------------------------------------------------------------
-- Text, buttons, panels
---------------------------------------------------------------------------------------------------

function UI.Text(parent, size, colour)
  local fs = parent:CreateFontString(nil, "OVERLAY", FONTS[size or "normal"] or FONTS.normal)
  fs:SetJustifyH("LEFT")
  SetColour(fs, colour)
  return fs
end

function UI.Button(parent, text, width, onClick)
  local b = CreateFrame("Button", nil, parent, "UIPanelButtonTemplate")
  b:SetSize(width or 100, 22)
  b:SetText(text or "")
  local where = "click:" .. tostring(text)
  b:SetScript("OnClick", function(self, mouseButton)
    Call(where, onClick, self, mouseButton)
  end)
  return b
end

function UI.Panel(parent)
  local p = CreateFrame("Frame", nil, parent, BACKDROP_TEMPLATE)
  if p.SetBackdrop then
    p:SetBackdrop(BACKDROP)
    p:SetBackdropColor(0.05, 0.05, 0.05, 0.85)
    p:SetBackdropBorderColor(0.5, 0.5, 0.5, 1)
  end
  return p
end

---------------------------------------------------------------------------------------------------
-- Check box
---------------------------------------------------------------------------------------------------

function UI.Check(parent, label, getter, setter)
  local cb = CreateFrame("CheckButton", nil, parent, "UICheckButtonTemplate")
  cb:SetSize(24, 24)
  local own = cb.Text or cb.text
  if own then own:SetText("") end
  local fs = UI.Text(cb, "normal")
  fs:SetPoint("LEFT", cb, "RIGHT", 2, 1)
  fs:SetText(label or "")
  cb.label = fs
  cb:SetHitRectInsets(0, -(fs:GetStringWidth() + 6), 0, 0)   -- the label is clickable too

  function cb:Refresh()
    if type(getter) ~= "function" then return end
    local ok, v = pcall(getter)
    if ok then
      self:SetChecked(v and true or false)
    else
      ns.LogError("check:" .. tostring(label), v)
    end
  end

  local where = "check:" .. tostring(label)
  cb:SetScript("OnClick", function(self)
    Call(where, setter, self:GetChecked() and true or false)
  end)
  cb:SetScript("OnShow", function(self) self:Refresh() end)
  cb:Refresh()
  return cb
end

---------------------------------------------------------------------------------------------------
-- Edit boxes
---------------------------------------------------------------------------------------------------

local function ClearFocus(self) self:ClearFocus() end

function UI.Edit(parent, width, onChange)
  local e = CreateFrame("EditBox", nil, parent, "InputBoxTemplate")
  e:SetSize(width or 120, 20)
  e:SetAutoFocus(false)
  e:SetScript("OnTextChanged", function(self, userInput)
    if userInput then Call("edit", onChange, self:GetText()) end
  end)
  e:SetScript("OnEnterPressed", ClearFocus)
  e:SetScript("OnEscapePressed", ClearFocus)
  return e
end

function UI.MoneyInput(parent, onChange)
  local obj = {}
  local f = CreateFrame("Frame", nil, parent)
  f:SetSize(190, 22)
  obj.frame = f

  local function Changed()
    Call("money", onChange, obj:GetValue())
  end

  local function Box(width, letters)
    local e = CreateFrame("EditBox", nil, f, "InputBoxTemplate")
    e:SetSize(width, 20)
    e:SetAutoFocus(false)
    e:SetNumeric(true)
    e:SetMaxLetters(letters)
    e:SetJustifyH("RIGHT")
    e:SetScript("OnTextChanged", function(_, userInput)
      if userInput then Changed() end
    end)
    e:SetScript("OnEnterPressed", ClearFocus)
    e:SetScript("OnEscapePressed", ClearFocus)
    return e
  end

  local gold, silver, copper = Box(70, 7), Box(28, 2), Box(28, 2)
  gold:SetPoint("LEFT", f, "LEFT", 6, 0)
  local g = UI.Text(f, "normal", { 1, 0.82, 0 })
  g:SetPoint("LEFT", gold, "RIGHT", 2, 0)
  g:SetText("g")
  silver:SetPoint("LEFT", g, "RIGHT", 10, 0)
  local s = UI.Text(f, "normal", { 0.8, 0.8, 0.85 })
  s:SetPoint("LEFT", silver, "RIGHT", 2, 0)
  s:SetText("s")
  copper:SetPoint("LEFT", s, "RIGHT", 10, 0)
  local c = UI.Text(f, "normal", { 0.85, 0.55, 0.3 })
  c:SetPoint("LEFT", copper, "RIGHT", 2, 0)
  c:SetText("c")
  gold:SetScript("OnTabPressed", function() silver:SetFocus() end)
  silver:SetScript("OnTabPressed", function() copper:SetFocus() end)
  copper:SetScript("OnTabPressed", function() gold:SetFocus() end)
  obj.gold, obj.silver, obj.copper = gold, silver, copper

  function obj:GetValue()
    local gv, sv, cv = tonumber(gold:GetText()), tonumber(silver:GetText()), tonumber(copper:GetText())
    if not gv and not sv and not cv then return nil end
    return (gv or 0) * 10000 + (sv or 0) * 100 + (cv or 0)
  end

  function obj:SetValue(v)
    v = tonumber(v)
    if not v then
      gold:SetText("")
      silver:SetText("")
      copper:SetText("")
      return
    end
    v = floor(v + 0.5)
    if v < 0 then v = 0 end
    local gv, sv, cv = floor(v / 10000), floor(v / 100) % 100, v % 100
    gold:SetText(gv > 0 and tostring(gv) or "")
    silver:SetText((gv > 0 or sv > 0) and tostring(sv) or "")
    copper:SetText(tostring(cv))
  end

  function obj:ClearFocus()
    gold:ClearFocus()
    silver:ClearFocus()
    copper:ClearFocus()
  end

  return obj
end

---------------------------------------------------------------------------------------------------
-- Choice: a button that opens our own small menu
---------------------------------------------------------------------------------------------------

local openMenu   -- only one menu is open at a time
local ITEM_H = 18

function UI.Choice(parent, options, onChange)
  local obj = { options = options or {} }

  local b = UI.Button(parent, "", 140, function() obj:Toggle() end)
  obj.frame = b
  local arrow = b:CreateTexture(nil, "OVERLAY")
  arrow:SetSize(12, 12)
  arrow:SetPoint("RIGHT", b, "RIGHT", -6, 0)
  arrow:SetTexture("Interface\\ChatFrame\\ChatFrameExpandArrow")
  if arrow.SetRotation then arrow:SetRotation(-math.pi / 2) end

  local menu = UI.Panel(b)
  menu:SetFrameStrata("FULLSCREEN_DIALOG")
  menu:SetPoint("TOPLEFT", b, "BOTTOMLEFT", 0, 2)
  menu:EnableMouse(true)
  menu:Hide()
  if menu.SetBackdropColor then menu:SetBackdropColor(0.05, 0.05, 0.05, 0.97) end

  local items = {}
  local function Build()
    for i, opt in ipairs(obj.options) do
      local it = items[i]
      if not it then
        it = CreateFrame("Button", nil, menu)
        it:SetHeight(ITEM_H)
        it:SetPoint("TOPLEFT", menu, "TOPLEFT", 6, -6 - (i - 1) * ITEM_H)
        it:SetPoint("RIGHT", menu, "RIGHT", -6, 0)
        local hl = it:CreateTexture(nil, "HIGHLIGHT")
        hl:SetAllPoints()
        hl:SetColorTexture(1, 1, 1, 0.15)
        it.text = UI.Text(it, "normal")
        it.text:SetPoint("LEFT", it, "LEFT", 4, 0)
        it.text:SetPoint("RIGHT", it, "RIGHT", -4, 0)
        it:SetScript("OnClick", function(self)
          local o = obj.options[self.index]
          menu:Hide()
          if not o then return end
          obj:SetValue(o.value)
          Call("choice", onChange, o.value)
        end)
        items[i] = it
      end
      it.index = i
      it.text:SetText(opt.text or tostring(opt.value))
      it:Show()
    end
    for i = #obj.options + 1, #items do items[i]:Hide() end
    menu:SetSize(max(b:GetWidth(), 100), #obj.options * ITEM_H + 12)
  end

  function obj:Toggle()
    if menu:IsShown() then
      menu:Hide()
      return
    end
    if openMenu and openMenu ~= menu then openMenu:Hide() end
    Build()
    menu:Show()
    openMenu = menu
  end

  function obj:SetValue(v)
    self.value = v
    local text = ""
    for _, opt in ipairs(self.options) do
      if opt.value == v then text = opt.text or tostring(v) end
    end
    b:SetText(text)
  end

  function obj:GetValue()
    return self.value
  end

  function obj:SetOptions(opts)
    self.options = opts or {}
    if menu:IsShown() then Build() end
    self:SetValue(self.value)
  end

  b:HookScript("OnHide", function() menu:Hide() end)
  return obj
end

---------------------------------------------------------------------------------------------------
-- List: a virtual list. Only the visible rows exist as frames; the mouse wheel and the scroll bar
-- move an offset into the data. No OnUpdate.
---------------------------------------------------------------------------------------------------

local HEADER_H = 18
local BAR_W = 12

function UI.List(parent, columns, rowHeight, onRowClick)
  local obj = {
    columns = columns or {},
    rowHeight = rowHeight or 18,
    data = {},
    offset = 0,
    visible = 0,
    rows = {},
  }
  local f = CreateFrame("Frame", nil, parent)
  f:SetSize(300, 200)
  obj.frame = f
  local failed = {}   -- a broken column is logged once, not on every redraw

  -- Column positions inside a row.
  local x = 4
  for _, col in ipairs(obj.columns) do
    col._x = x
    x = x + (col.width or 80)
  end

  for _, col in ipairs(obj.columns) do
    local h = UI.Text(f, "small", { 1, 0.82, 0 })
    h:SetPoint("TOPLEFT", f, "TOPLEFT", 2 + col._x, -3)
    h:SetWidth((col.width or 80) - 4)
    h:SetJustifyH(col.align or "LEFT")
    h:SetWordWrap(false)
    h:SetText(col.title or "")
  end

  local empty = UI.Text(f, "normal", { 0.6, 0.6, 0.6 })
  empty:SetPoint("TOP", f, "TOP", 0, -HEADER_H - 12)
  empty:Hide()

  local bar = CreateFrame("Slider", nil, f)
  bar:SetOrientation("VERTICAL")
  bar:SetPoint("TOPRIGHT", f, "TOPRIGHT", -1, -HEADER_H)
  bar:SetPoint("BOTTOMRIGHT", f, "BOTTOMRIGHT", -1, 2)
  bar:SetWidth(BAR_W)
  local track = bar:CreateTexture(nil, "BACKGROUND")
  track:SetAllPoints()
  track:SetColorTexture(0, 0, 0, 0.35)
  bar:SetThumbTexture("Interface\\Buttons\\UI-ScrollBar-Knob")
  local thumb = bar:GetThumbTexture()
  if thumb then thumb:SetSize(BAR_W + 6, 22) end
  bar:SetMinMaxValues(0, 0)
  bar:SetValueStep(1)
  if bar.SetObeyStepOnDrag then bar:SetObeyStepOnDrag(true) end
  bar:SetValue(0)
  local updating = false
  bar:SetScript("OnValueChanged", function(_, value)
    if updating then return end
    local v = floor(value + 0.5)
    if v ~= obj.offset then
      obj.offset = v
      obj:Refresh()
    end
  end)

  local function CellText(c, col, d)
    if type(col.text) == "function" then
      local ok, s, r, g, b = pcall(col.text, d)
      if ok then return s, r, g, b end
      if not failed[c] then
        failed[c] = true
        ns.LogError("list:" .. tostring(col.key or c), s)
      end
      return "?"
    end
    local v = col.key and d[col.key]
    if v == nil then return "" end
    return tostring(v)
  end

  local function CellIcon(c, col, d)
    local ok, tex = pcall(col.icon, d)
    if ok then return tex end
    if not failed["i" .. c] then
      failed["i" .. c] = true
      ns.LogError("list:icon:" .. tostring(col.key or c), tex)
    end
    return nil
  end

  local function OnEnter(self)
    local d = self.data
    if not d or type(d.link) ~= "string" then return end
    GameTooltip:SetOwner(self, "ANCHOR_RIGHT")
    if pcall(GameTooltip.SetHyperlink, GameTooltip, d.link) then
      GameTooltip:Show()
    else
      GameTooltip:Hide()
    end
  end

  local function OnLeave(self)
    if GameTooltip:GetOwner() == self then GameTooltip:Hide() end
  end

  local function OnClick(self, mouseButton)
    if self.data then Call("list:click", onRowClick, self.data, mouseButton, self) end
  end

  local function MakeRow(i)
    local rh = obj.rowHeight
    local r = CreateFrame("Button", nil, f)
    r:SetHeight(rh)
    r:SetPoint("TOPLEFT", f, "TOPLEFT", 2, -HEADER_H - (i - 1) * rh)
    r:SetPoint("RIGHT", bar, "LEFT", -2, 0)
    r:RegisterForClicks("LeftButtonUp", "RightButtonUp")
    if i % 2 == 0 then
      local stripe = r:CreateTexture(nil, "BACKGROUND")
      stripe:SetAllPoints()
      stripe:SetColorTexture(1, 1, 1, 0.03)
    end
    local mark = r:CreateTexture(nil, "BORDER")
    mark:SetAllPoints()
    mark:SetColorTexture(0.2, 0.8, 0.2, 0.18)
    mark:Hide()
    r.mark = mark
    local hl = r:CreateTexture(nil, "HIGHLIGHT")
    hl:SetAllPoints()
    hl:SetColorTexture(1, 1, 1, 0.12)
    r.cells, r.icons = {}, {}
    for c, col in ipairs(obj.columns) do
      local w = col.width or 80
      local fs = UI.Text(r, "small")
      if col.icon then
        local tex = r:CreateTexture(nil, "ARTWORK")
        tex:SetSize(rh - 2, rh - 2)
        tex:SetPoint("LEFT", r, "LEFT", col._x, 0)
        r.icons[c] = tex
        fs:SetPoint("LEFT", r, "LEFT", col._x + rh, 0)
        fs:SetWidth(max(4, w - rh - 4))
      else
        fs:SetPoint("LEFT", r, "LEFT", col._x, 0)
        fs:SetWidth(max(4, w - 4))
      end
      fs:SetJustifyH(col.align or "LEFT")
      fs:SetWordWrap(false)
      r.cells[c] = fs
    end
    r:SetScript("OnClick", OnClick)
    r:SetScript("OnEnter", OnEnter)
    r:SetScript("OnLeave", OnLeave)
    r:Hide()
    return r
  end

  function obj:Refresh()
    local h = f:GetHeight() or 0
    local visible = max(0, floor((h - HEADER_H - 2) / self.rowHeight))
    self.visible = visible
    for i = #self.rows + 1, visible do self.rows[i] = MakeRow(i) end
    local n = #self.data
    local maxOff = max(0, n - visible)
    if self.offset > maxOff then self.offset = maxOff end
    if self.offset < 0 then self.offset = 0 end
    for i = 1, #self.rows do
      local r = self.rows[i]
      local d = nil
      if i <= visible then d = self.data[self.offset + i] end
      r.data = d
      if d then
        for c, col in ipairs(self.columns) do
          local s, cr, cg, cb = CellText(c, col, d)
          local fs = r.cells[c]
          fs:SetText(s ~= nil and tostring(s) or "")
          fs:SetTextColor(cr or 1, cg or 1, cb or 1)
          local icon = r.icons[c]
          if icon then
            local tex = CellIcon(c, col, d)
            if tex then
              icon:SetTexture(tex)
              icon:Show()
            else
              icon:Hide()
            end
          end
        end
        local marked = false
        if self.highlight then
          local ok, v = pcall(self.highlight, d)
          marked = ok and v and true or false
        end
        r.mark:SetShown(marked)
        r:Show()
      else
        r:Hide()
      end
    end
    updating = true
    bar:SetMinMaxValues(0, maxOff)
    bar:SetValue(self.offset)
    updating = false
    bar:SetShown(maxOff > 0)
    empty:SetShown(n == 0 and (empty:GetText() or "") ~= "")
  end

  function obj:SetData(rows, keepScroll)
    self.data = type(rows) == "table" and rows or {}
    if not keepScroll then self.offset = 0 end
    self:Refresh()
  end

  function obj:SetHighlight(fn)
    self.highlight = fn
    self:Refresh()
  end

  function obj:SetEmptyText(text)
    empty:SetText(text or "")
    self:Refresh()
  end

  function obj:Scroll(lines)
    self.offset = self.offset + lines
    self:Refresh()
  end

  f:EnableMouseWheel(true)
  f:SetScript("OnMouseWheel", function(_, delta)
    obj:Scroll(-delta * 3)
  end)
  f:SetScript("OnSizeChanged", function() obj:Refresh() end)
  f:SetScript("OnShow", function() obj:Refresh() end)

  return obj
end

---------------------------------------------------------------------------------------------------
-- Dialog: a modal panel inside its parent (the tab). It covers the parent and swallows its clicks.
---------------------------------------------------------------------------------------------------

function UI.Dialog(parent, title)
  local obj = {}

  local cover = CreateFrame("Frame", nil, parent)
  cover:SetAllPoints(parent)
  cover:SetFrameLevel(parent:GetFrameLevel() + 50)
  cover:EnableMouse(true)
  cover:EnableMouseWheel(true)
  cover:SetScript("OnMouseWheel", function() end)
  local shade = cover:CreateTexture(nil, "BACKGROUND")
  shade:SetAllPoints()
  shade:SetColorTexture(0, 0, 0, 0.55)
  cover:Hide()

  local box = UI.Panel(cover)
  box:SetSize(380, 160)
  box:SetPoint("CENTER", cover, "CENTER", 0, 20)
  if box.SetBackdropColor then box:SetBackdropColor(0.05, 0.05, 0.05, 0.97) end

  local head = UI.Text(box, "large")
  head:SetPoint("TOP", box, "TOP", 0, -12)
  head:SetText(title or "")

  local body = UI.Text(box, "normal")
  body:SetPoint("TOPLEFT", box, "TOPLEFT", 16, -40)
  body:SetPoint("TOPRIGHT", box, "TOPRIGHT", -16, -40)
  body:SetJustifyH("CENTER")
  body:SetJustifyV("TOP")
  body:SetWordWrap(true)

  local function Finish(which)
    local fn = obj[which]
    obj.onAccept, obj.onCancel = nil, nil
    cover:Hide()
    if fn then fn() end   -- already inside the button's ns.Safe
  end

  local accept = UI.Button(box, "OK", 130, function() Finish("onAccept") end)
  accept:SetPoint("BOTTOMRIGHT", box, "BOTTOM", -6, 14)
  local cancel = UI.Button(box, "Cancel", 130, function() Finish("onCancel") end)
  cancel:SetPoint("BOTTOMLEFT", box, "BOTTOM", 6, 14)

  local function Fit()
    local h = body:GetStringHeight() or 0
    box:SetHeight(max(150, h + 100))
  end

  -- Hidden because the tab was hidden (not by us): treat it as Cancel.
  cover:SetScript("OnHide", function(self)
    if not self:IsShown() then return end
    local fn = obj.onCancel
    obj.onAccept, obj.onCancel = nil, nil
    self:Hide()
    if fn then ns.Safe("dialog:cancel", fn) end
  end)

  function obj:Show(text, acceptText, onAccept, cancelText, onCancel)
    body:SetText(text or "")
    accept:SetText(acceptText or "OK")
    cancel:SetText(cancelText or "Cancel")
    self.onAccept, self.onCancel = onAccept, onCancel
    cover:Show()
    Fit()
  end

  function obj:Hide()
    self.onAccept, self.onCancel = nil, nil
    cover:Hide()
  end

  function obj:SetText(text)
    body:SetText(text or "")
    Fit()
  end

  function obj:IsShown()
    return cover:IsShown()
  end

  obj.frame = cover
  return obj
end
