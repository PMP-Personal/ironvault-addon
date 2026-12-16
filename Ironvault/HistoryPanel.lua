--[[
Ironvault - HistoryPanel.lua

Price history for the item selected on the Ironvault Sell tab:
  * the daily lowest ask from History.lua (written by the desktop tool from Blizzard's API; asks, not
    sales), never older than 28 days and never from a file made more than 28 days ago;
  * your own past posts of that item from IronvaultDB events (kind "post", every character), which the
    addon keeps for 60 days.

Layout: one bordered panel with two halves side by side, the daily lowest asks on the left and your
posts on the right. Selling.lua shows it in place of the listings table when "History" is chosen.

SAFETY: display only. Reads ns.history and IronvaultDB; no queries, no actions, no timers.

API:
  ns.HistoryOf(id) -> array of {day = yyyymmdd, min = copper per unit, units = most listed}, newest first
                      (empty when there is no data or it is too old)
  ns.HistoryPanel.Posts(id, suffix?, limit?) -> array of your post events for that item, newest first
  ns.HistoryPanel.Create(parent) -> obj; obj.frame, obj:SetItem(itemID | nil, suffix | nil)
]]

local _, ns = ...
ns.loaded["HistoryPanel.lua"] = true

ns.HistoryPanel = ns.HistoryPanel or {}
local HP = ns.HistoryPanel

local MAX_AGE = 28 * 86400       -- Blizzard API data is not shown past this (terms: 30 days)
local POSTS_SHOWN = 40
local GREY = 0.6

local MONTHS = { "Jan", "Feb", "Mar", "Apr", "May", "Jun", "Jul", "Aug", "Sep", "Oct", "Nov", "Dec" }
local DURATION = { [1] = "2h", [2] = "8h", [3] = "24h" }

local floor = math.floor

---------------------------------------------------------------------------------------------------
-- Data
---------------------------------------------------------------------------------------------------

-- The history table and its age in seconds, or nil when missing or made more than 28 days ago.
local function History()
  local H = ns.history
  if type(H) ~= "table" or type(H.h) ~= "table" then return nil end
  local made = tonumber(H.made)
  if not made then return nil end
  local now = ns.now()
  if now - made > MAX_AGE then return nil end
  local age = now - (tonumber(H.at) or made)
  if age < 0 then age = 0 end
  return H, age
end

function ns.HistoryOf(id)
  local out = {}
  id = tonumber(id)
  if not id then return out end
  local H = History()
  if not H then return out end
  local raw = H.h[id] or H.h[tostring(id)]
  if type(raw) ~= "string" then return out end
  local cutoff = tonumber(date("%Y%m%d", ns.now() - MAX_AGE)) or 0
  for day, m, n in raw:gmatch("(%d+):(%d*):(%d*)") do
    day = tonumber(day)
    if day and day >= cutoff then
      out[#out + 1] = { day = day, min = tonumber(m), units = tonumber(n) or 0 }
    end
  end
  table.sort(out, function(a, b) return a.day > b.day end)
  return out
end

-- Your post events for an item, newest first. With a random suffix, only posts of that suffix.
function HP.Posts(id, suffix, limit)
  local out = {}
  local db = ns.db
  if not id or type(db) ~= "table" or type(db.events) ~= "table" then return out end
  limit = limit or POSTS_SHOWN
  local events = db.events
  local chars = type(db.chars) == "table" and db.chars or {}
  for i = #events, 1, -1 do
    local e = events[i]
    if type(e) == "table" and e.k == "post" and tonumber(e.id) == id
        and (not suffix or suffix == 0 or ns.LinkSuffix(e.link) == suffix) then
      local c = chars[e.c]
      out[#out + 1] = {
        t = tonumber(e.t) or 0,
        count = tonumber(e.count) or 1,
        unit = tonumber(e.buyout),
        duration = tonumber(e.duration),
        unconfirmed = e.unconfirmed and true or false,
        who = type(c) == "table" and (ns.str(c.name) or ns.str(c.full)) or "?",
      }
      if #out >= limit then break end
    end
  end
  return out
end

local function DayText(day)
  local m = floor(day / 100) % 100
  local d = day % 100
  return string.format("%d %s", d, MONTHS[m] or "?")
end

---------------------------------------------------------------------------------------------------
-- The panel
---------------------------------------------------------------------------------------------------

local DAY_COLUMNS = {
  { key = "day", title = "Day", width = 64, align = "LEFT",
    text = function(r) return DayText(r.day) end },
  { key = "min", title = "Lowest ask", width = 104, align = "RIGHT",
    text = function(r)
      if r.min then return ns.Money(r.min) end
      return "none listed", GREY, GREY, GREY
    end },
  { key = "units", title = "Most listed", width = 64, align = "RIGHT",
    text = function(r) return tostring(r.units or 0) end },
}

local POST_COLUMNS = {
  { key = "t", title = "Date", width = 50, align = "LEFT",
    text = function(r)
      if r.unconfirmed then return date("%d %b", r.t), GREY, GREY, GREY end
      return date("%d %b", r.t)
    end },
  { key = "count", title = "Qty", width = 34, align = "RIGHT",
    text = function(r) return tostring(r.count) end },
  { key = "unit", title = "Each", width = 92, align = "RIGHT",
    text = function(r)
      if not r.unit or r.unit <= 0 then return "?", GREY, GREY, GREY end
      if r.unconfirmed then return ns.Money(r.unit), GREY, GREY, GREY end
      return ns.Money(r.unit)
    end },
  { key = "who", title = "Who", width = 60, align = "LEFT",
    text = function(r)
      local d = r.duration and DURATION[r.duration]
      local s = r.who or "?"
      if d then s = s .. " " .. d end
      return s, GREY, GREY, GREY
    end },
}

local Obj = {}
Obj.__index = Obj

function Obj:SetItem(id, suffix)
  self.id, self.suffix = id, suffix
  if not id then
    self.dayTitle:SetText("Daily lowest ask (Blizzard API)")
    self.dayNote:SetText("Select an item.")
    self.days:SetData({})
    self.posts:SetData({})
    self.postNote:SetText("")
    return
  end
  local H, age = History()
  local days = ns.HistoryOf(id)
  if H then
    self.dayTitle:SetText("Daily lowest ask (Blizzard API, " .. ns.AgeText(age) .. ")")
  else
    self.dayTitle:SetText("Daily lowest ask (Blizzard API)")
  end
  if #days == 0 then
    if H then
      self.dayNote:SetText("No history for this item.")
    else
      self.dayNote:SetText("No history file, or it is older than 28 days.")
    end
  elseif suffix and suffix ~= 0 then
    self.dayNote:SetText("Asks, not sales. All suffixes together.")
  else
    self.dayNote:SetText("Asks, not sales.")
  end
  self.days:SetData(days)

  local posts = HP.Posts(id, suffix, POSTS_SHOWN)
  self.posts:SetData(posts)
  if #posts == 0 then
    self.postNote:SetText("None in the last 60 days.")
  elseif suffix and suffix ~= 0 then
    self.postNote:SetText("This suffix only. Grey: not confirmed by the game.")
  else
    self.postNote:SetText("Grey: not confirmed by the game.")
  end
end

function HP.Create(parent)
  if not ns.UI then return nil end      -- UI.lua missing
  local self = setmetatable({}, Obj)
  local frame = ns.UI.Panel(parent)
  self.frame = frame

  -- Two halves side by side: the daily lowest ask on the left, your posts on the right.
  local function Title(x, anchorPoint, rightPoint, rightX)
    local t = ns.UI.Text(frame, "small")
    t:SetPoint("TOPLEFT", frame, anchorPoint, x, -6)
    t:SetPoint("RIGHT", frame, rightPoint, rightX, 0)
    t:SetJustifyH("LEFT")
    t:SetWordWrap(false)
    return t
  end

  local function Note(above)
    local t = ns.UI.Text(frame, "small")
    t:SetPoint("TOPLEFT", above, "BOTTOMLEFT", 0, -2)
    t:SetPoint("RIGHT", above, "RIGHT", 0, 0)
    t:SetJustifyH("LEFT")
    t:SetWordWrap(false)
    t:SetTextColor(GREY, GREY, GREY)
    return t
  end

  self.dayTitle = Title(8, "TOPLEFT", "TOP", -6)
  self.dayNote = Note(self.dayTitle)

  local days = ns.UI.List(frame, DAY_COLUMNS, 16, function() end)
  days.frame:SetPoint("TOPLEFT", frame, "TOPLEFT", 4, -36)
  days.frame:SetPoint("BOTTOMRIGHT", frame, "BOTTOM", -3, 4)
  self.days = days

  local divider = frame:CreateTexture(nil, "ARTWORK")
  divider:SetColorTexture(1, 1, 1, 0.12)
  divider:SetWidth(1)
  divider:SetPoint("TOP", frame, "TOP", 0, -6)
  divider:SetPoint("BOTTOM", frame, "BOTTOM", 0, 6)

  local postTitle = Title(8, "TOP", "RIGHT", -8)
  postTitle:SetText("Your posts (all characters)")
  self.postNote = Note(postTitle)

  local posts = ns.UI.List(frame, POST_COLUMNS, 16, function() end)
  posts.frame:SetPoint("TOPLEFT", frame, "TOP", 3, -36)
  posts.frame:SetPoint("BOTTOMRIGHT", frame, "BOTTOMRIGHT", -4, 4)
  self.posts = posts

  self:SetItem(nil)
  return self
end
