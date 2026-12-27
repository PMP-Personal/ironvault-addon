--[[
Ironvault - MailNames.lua

The To: box of the Send Mail page suggests only names you know: your own characters (every account's, from
Uses.lua, plus this account's from IronvaultDB.chars) and anyone you have mailed. The game's own suggestions
(people nearby, recent contacts, guild) are left out. Any name can still be typed. Setting: mail_names.

  IronvaultDB.mail_known[lower-case name] = { name =, t = }   names a mail was sent to (t: the last time).
  Added when the game says the mail was sent (MAIL_SEND_SUCCESS), never for a failed one. Filled the first
  time from the mails already recorded. Never pruned.

SAFETY (Core.lua's rules): suggestions only. It never sends mail, never presses anything and never moves the
focus; it only fills in the rest of the name you are typing, as the game's own suggestions do.
  * One field of one Blizzard frame is cleared: SendMailNameEditBox.autoCompleteSource. Without it the game's
    code skips its own suggestions for this box before it touches the suggestion window it shares with chat,
    so nothing of ours reaches that window. Giving the box our own source instead would.
  * It is not put back: turning the setting off takes effect after /reload.
  * The typing is followed by post-hooks on the game's AutoCompleteEditBox_* functions; no script of the box
    is set or hooked. The list is our own frame.
]]

local _, ns = ...
ns.loaded["MailNames.lua"] = true

local MAX_ROWS = 6
local ROW_H = 16

local claimed = false    -- the game's suggestions are off for the box, ours are on
local typed = ""         -- what the player typed last (without the part we filled in)
local list               -- our suggestion list
local sending            -- the recipient of the mail being sent

---------------------------------------------------------------------------------------------------
-- The names
---------------------------------------------------------------------------------------------------

local function Known()
  local db = ns.db
  if not db then return {} end
  if type(db.mail_known) ~= "table" then
    db.mail_known = {}
    for _, e in ipairs(db.events or {}) do
      if type(e) == "table" and e.k == "mail_send" and not e.failed and ns.str(e.to) then
        db.mail_known[e.to:lower()] = { name = e.to, t = e.t }
      end
    end
  end
  return db.mail_known
end

-- Names starting with `text` (any case): your characters by name, then people mailed, newest first.
local function Matches(text)
  local want = text:lower()
  local out, seen = {}, {}
  if ns.char and ns.char.full then seen[ns.char.full:lower()] = true end   -- not yourself
  local function Take(into, name, t)
    name = ns.str(name)
    local key = name and name:lower()
    if key and not seen[key] and key:sub(1, #want) == want then
      seen[key] = true
      into[#into + 1] = { name = name, t = t or 0 }
    end
  end
  for _, c in pairs(ns.db and ns.db.chars or {}) do
    if type(c) == "table" then Take(out, c.full) end
  end
  local uses = ns.ironvaultUses
  if type(uses) == "table" and type(uses.chars) == "table" then
    for _, name in ipairs(uses.chars) do Take(out, name) end
  end
  table.sort(out, function(a, b) return a.name < b.name end)
  local mailed = {}
  for _, e in pairs(Known()) do
    if type(e) == "table" then Take(mailed, e.name, tonumber(e.t)) end
  end
  table.sort(mailed, function(a, b)
    if a.t ~= b.t then return a.t > b.t end
    return a.name < b.name
  end)
  for _, e in ipairs(mailed) do out[#out + 1] = e end
  return out
end

---------------------------------------------------------------------------------------------------
-- The list under the box
---------------------------------------------------------------------------------------------------

local function HideList()
  if list then list:Hide() end
end

local function MakeList(box)
  list = ns.UI.Panel(box)
  list:SetFrameStrata("TOOLTIP")
  list:SetPoint("TOPLEFT", box, "BOTTOMLEFT", -8, 2)
  list:EnableMouse(true)
  if list.SetBackdropColor then list:SetBackdropColor(0.05, 0.05, 0.05, 0.97) end
  list.rows = {}
  for i = 1, MAX_ROWS do
    local row = CreateFrame("Button", nil, list)
    row:SetHeight(ROW_H)
    row:SetPoint("TOPLEFT", list, "TOPLEFT", 6, -6 - (i - 1) * ROW_H)
    row:SetPoint("RIGHT", list, "RIGHT", -6, 0)
    local hl = row:CreateTexture(nil, "HIGHLIGHT")
    hl:SetAllPoints()
    hl:SetColorTexture(1, 1, 1, 0.15)
    row.text = ns.UI.Text(row, "normal")
    row.text:SetPoint("LEFT", row, "LEFT", 4, 0)
    row:SetScript("OnClick", function(self)
      ns.Safe("mail names: pick", function()
        HideList()
        typed = self.name
        box:SetText(self.name)
        box:SetCursorPosition(#self.name)
      end)
    end)
    list.rows[i] = row
  end
end

local function ShowList(box, names)
  if not list then MakeList(box) end
  local width = 120
  for i, row in ipairs(list.rows) do
    local e = names[i]
    row.name = e and e.name
    row.text:SetText(e and e.name or "")
    row:SetShown(e ~= nil)
    if e then width = math.max(width, (row.text:GetStringWidth() or 0) + 24) end
  end
  list:SetSize(width, math.min(#names, MAX_ROWS) * ROW_H + 12)
  list:Show()
end

---------------------------------------------------------------------------------------------------
-- Following the typing
---------------------------------------------------------------------------------------------------

local function OnTyped(box)
  local text = box:GetText() or ""
  local grew = #text > #typed      -- deleting never fills the name in again
  typed = text
  if text == "" then
    HideList()
    return
  end
  local names = Matches(text)
  if #names == 0 or (#names == 1 and names[1].name:lower() == text:lower()) then
    HideList()
    return
  end
  ShowList(box, names)
  local best = names[1].name
  if grew and #best > #text and box:GetCursorPosition() == #text then
    box:SetText(best)                        -- the rest is selected, so typing on replaces it
    box:HighlightText(#text, #best)
    box:SetCursorPosition(#text)
  end
end

ns.Hook(nil, "AutoCompleteEditBox_OnTextChanged", function(box, userInput)
  if not claimed or box ~= SendMailNameEditBox then return end
  if userInput then
    OnTyped(box)
  elseif box:GetText() == "" then            -- the page was cleared (mail sent)
    typed = ""
    HideList()
  end
end)

ns.Hook(nil, "AutoCompleteEditBox_OnEditFocusLost", function(box)
  if claimed and box == SendMailNameEditBox then HideList() end
end)

local function Claim()
  local box = SendMailNameEditBox
  if claimed or not box or not ns.UI or not ns.Setting("mail_names") then return end
  box.autoCompleteSource = nil
  claimed = true
end

ns.On("MAIL_SHOW", function()
  Known()
  Claim()
end)
ns.OnSettingChanged("mail_names", Claim)

---------------------------------------------------------------------------------------------------
-- Remembering who was mailed
---------------------------------------------------------------------------------------------------

ns.Hook(nil, "SendMail", function(recipient)
  sending = ns.str(recipient)
end)

ns.On("MAIL_SEND_SUCCESS", function()
  local name = sending and strtrim(sending) or ""
  sending = nil
  if name == "" then return end
  Known()[name:lower()] = { name = name, t = ns.now() }
end)

ns.On("MAIL_FAILED", function() sending = nil end)
