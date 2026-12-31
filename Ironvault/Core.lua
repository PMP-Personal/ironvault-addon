--[[
Ironvault - Core.lua

Ironvault records what the player does and writes it into its own SavedVariables (IronvaultDB); a
desktop tool reads that file later. It shows the desktop tool's auction prices on item tooltips
(Prices.lua, Tooltip.lua) and crafting cost and profit in the profession window (Crafting.lua). Since
2.0.0 it also has its own Sell and Shop tabs in the auction house, where it searches, posts, buys and
cancels for the player, but only when the player clicks.
The format is documented in docs/addon-format.md of the Ironvault project; this addon follows it.

SAFETY RULES (Blizzard's terms come first - these are hard rules for every file of this addon)
  * One press, one action (decided 14 Dec 2026). The addon may search, post, buy and
    cancel on the auction house, but only when the player clicks or presses a key, and one press
    does one action. Nothing is queued, repeated, timed or done in the background. Outside the
    auction house it never acts (except Bag room, Merchants and Spell ranks, below): it never sells, mails, loots, crafts, casts, targets, moves or uses
    an item. The one exception (2.1.0, docs/auction-ui-contracts.md section 10.4): the Disenchant
    window's button is a SecureActionButtonTemplate button, so Blizzard's own secure code casts one
    Disenchant on the chosen item per click. Ironvault's code itself never calls a cast function.
  * Bag room (2.2.0, decided 15 Dec 2026, docs/auction-ui-contracts.md section 11): only
    Rooms.lua may sell one stack to an open merchant (C_Container.UseContainerItem), move or combine one
    stack (two PickupContainerItem calls), delete one stack (only from the confirm button of its own
    dialog, after a first click) and take one loot slot (LootSlot); each directly in one button's click.
  * One file acts. Only Actions.lua calls the auction house's acting and query functions (PostItem,
    PostCommodity, PlaceBid, Start/Confirm/CancelCommoditiesPurchase, CancelAuction, CancelSell,
    Send*Query, RequestMoreBrowseResults, Refresh*SearchResults, ReplicateItems, QueryOwnedAuctions,
    QueryBids, SearchForFavorites, SearchForItemKeys). Each of its acting functions is wired only to
    a click on one of the addon's own buttons or rows. The game itself also requires a real click.
  * Hooks only record. The hooksecurefunc POST-hooks (Events.lua) read the arguments and write to
    IronvaultDB, so the ledger records Ironvault's own posts, buys and cancels like any other; one
    more on the recipe form's Init only updates Crafting.lua's own text. Nothing is replaced and
    nothing is called back from a hook.
  * Blizzard's frames are not changed. The auction house tabs are attached with LibAHTab (embedded
    unchanged, MIT): its own tab buttons and a post-hook on AuctionHouseFrame:SetDisplayMode that hides
    our tab frames; Blizzard's tab list is never extended. MailNames.lua clears one field of the mail
    page's To: box, so the game's own name suggestions stay off there (see that file). Ironvault's own code never calls
    PanelTemplates_*, UIDropDownMenu* or StaticPopupDialogs (they spread taint). No SetScript/HookScript
    on Blizzard frames, no writes to Blizzard globals.
  * Merchants (2.5.0, decided 16 Dec 2026): AutoMerchant.lua alone acts without a
    click on the addon's own buttons. When the player opens a merchant it sells grey items and repairs
    with the player's own gold, in one pass, as EllesmereUI and similar addons do. Settings can turn
    each off.
  * Spell ranks (decided 22 Dec 2026): RankBars.lua alone changes action bars, without a click. After the
    player learns a higher rank of a spell, it puts that rank where the previous highest one was, out of
    combat. A setting turns it off.
  * Item details (30 Dec 2026): ItemText.lua reads the game's own tooltips of items Ironvault lists, only when
    the player clicks "Read item details" in the settings; it asks for at most 10 unloaded items at a time.
  * No chat output, no addon messages, no network of any kind. The exceptions, both through ns.ChatLine
    and only in the player's own chat window, never sent anywhere: one line at login when files of a new
    release didn't load (2.4.0, see "Files" below), and one line saying what AutoMerchant.lua sold and
    repaired (2.5.0), and one line per spell RankBars.lua updated. No minimap button. One slash
    command, /ironvault (or /iv), only opens windows (DisenchantPanel.lua: `de`, `room`). Windows: the two
    auction house tabs, the Disenchant window, Make room, the Loot room card and the settings panel under Options > AddOns > Ironvault, built
    from the addon's own frames (UI.lua).
  * Never touches other addons: no writing of their variables, no loadstring/setfenv/getfenv. Reads only
    (2.2.0): QuestieDB through its published library (Quests.lua, read only) and EllesmereUI Bags'
    published slot-overlay registration (BagMarks.lua, our own textures on its buttons).
  * No OnUpdate and no repeating tickers (C_Timer.NewTicker). C_Timer.After is used only to coalesce
    this addon's own bookkeeping (for example one bag snapshot after a burst of bag events) and to
    spread the processing of a full scan's already received results over frames; never to query or act.
  * Every event and click handler runs inside pcall; failures go to IronvaultDB.errors.
  * The only globals are IronvaultDB and the shared LibStub loader (plus the tab buttons LibAHTab
    names itself, and the slash command's SLASH_IRONVAULT1/2 and SlashCmdList["IRONVAULT"]).

This file: the file check, saved-variable setup, pruning, the event dispatcher (every handler runs inside
pcall and failures go to IronvaultDB.errors), the event writer, the money context and money events, and
the shared helpers ns.Money and ns.AgeText.

Files (2.4.0): the game reads the .toc's file list only when it starts, so after an update that adds a
file, /reload loads the new versions of the old files but not the new file. Every file of the addon marks
itself in ns.loaded as its first statement (this file creates the table: it loads first, after Libs).
ns.FILES lists all of them; at ADDON_LOADED any file that didn't load is in ns.missing, the chat window
says once "Restart WoW to finish the Ironvault update", and so does the settings panel. Code that calls
into another file's module checks that the module is there, so a missing file switches off only what
needs it. The generated data files (ns.GENERATED) mark themselves too, but don't count as missing: one
written before 2.4.0 has no mark, and each reader already copes with no data.
]]

local addonName, ns = ...

ns.loaded = {}
ns.loaded["Core.lua"] = true

ns.VERSION = "2.13.0"
ns.SCHEMA = 1

-- Every file of the addon, in .toc order (Libs excluded). A test keeps this, the .toc and the files' own
-- ns.loaded marks in step.
ns.FILES = {
  "Core.lua", "Changes.lua", "State.lua", "Events.lua", "Gather.lua", "Instances.lua", "Prices.lua",
  "History.lua", "Lists.lua", "Settings.lua", "UI.lua", "Tooltip.lua", "Disenchant.lua", "DisenchantPanel.lua",
  "Uses.lua", "ItemText.lua", "Quests.lua", "Verdict.lua", "BagMarks.lua", "Rooms.lua", "AutoMerchant.lua", "BuyAmount.lua",
  "MailNames.lua", "RankBars.lua", "Crafting.lua", "Actions.lua",
  "Tabs.lua", "BagPanel.lua", "HistoryPanel.lua", "Selling.lua", "FullScan.lua", "Shopping.lua",
}
-- Written by the Ironvault app or desktop tool, not shipped with a release.
ns.GENERATED = { ["Prices.lua"] = true, ["History.lua"] = true, ["Lists.lua"] = true, ["Uses.lua"] = true }
ns.RESTART_TEXT = "Restart WoW to finish the Ironvault update"

local EVENT_KEEP = 60 * 86400       -- events older than this are dropped at login
local MAIL_SEEN_KEEP = 35 * 86400   -- mail signatures older than this are dropped at login
local MAX_ERRORS = 50
local MONEY_PAIR_WINDOW = 3         -- seconds a pending action waits for its PLAYER_MONEY delta
local CTX_GRACE = 1.5               -- seconds a just-closed frame still counts as the money context

---------------------------------------------------------------------------------------------------
-- Small helpers
---------------------------------------------------------------------------------------------------

local issecret = issecretvalue  -- exists only on clients that have "secret values"

-- Returns v, or nil when v is a secret value the addon may not read.
function ns.plain(v)
  if v == nil then return nil end
  if issecret then
    local ok, secret = pcall(issecret, v)
    if not ok or secret then return nil end
  end
  return v
end

function ns.num(v)
  v = ns.plain(v)
  if type(v) == "number" then return v end
  return nil
end

function ns.str(v)
  v = ns.plain(v)
  if type(v) == "string" and v ~= "" then return v end
  return nil
end

function ns.now()
  if GetServerTime then return GetServerTime() end
  return time()
end

function ns.round(x)
  return math.floor(x + 0.5)
end

-- Numeric id from a GUID such as "Creature-0-4379-0-12-1247-0000ABCD" or "GameObject-0-...-2040-...".
function ns.GuidID(guid)
  guid = ns.str(guid)
  if not guid then return nil end
  return tonumber(guid:match("^%a+%-%d+%-%d+%-%d+%-%d+%-(%d+)"))
end

-- Item links: |cff...|Hitem:itemID:enchant:gem1:gem2:gem3:gem4:suffixID:uniqueID:level:...|h[Name]|h|r
-- The random suffix id is the 7th number after "item:" (the field after the four gems). Negative
-- values are normal. 0 or empty means the item has no random suffix.
function ns.LinkItemID(link)
  if type(link) ~= "string" then return nil end
  return tonumber(link:match("item:(%d+)"))
end

function ns.LinkSuffix(link)
  if type(link) ~= "string" then return 0 end
  local s = link:match("item:%d+:[^:]*:[^:]*:[^:]*:[^:]*:[^:]*:(%-?%d+)")
  return tonumber(s) or 0
end

-- Copper -> coin text. Negative amounts get a minus sign. (In Tooltip.lua before 2.4.0.)
function ns.Money(c)
  c = math.floor(c + 0.5)
  if c < 0 then return "-" .. ns.Money(-c) end
  if GetMoneyString then return GetMoneyString(c, true) end
  local g, s, cp = math.floor(c / 10000), math.floor(c / 100) % 100, c % 100
  if g > 0 then return string.format("%dg %ds %dc", g, s, cp) end
  if s > 0 then return string.format("%ds %dc", s, cp) end
  return string.format("%dc", cp)
end

-- Seconds -> "12 min ago" / "5 h ago" / "3 days ago". (In Tooltip.lua before 2.4.0.)
function ns.AgeText(age)
  if age < 90 * 60 then return string.format("%d min ago", math.floor(age / 60)) end
  if age < 48 * 3600 then return string.format("%d h ago", math.floor(age / 3600)) end
  return string.format("%d days ago", math.floor(age / 86400))
end

-- Runs fn(...) in pcall; failures go to IronvaultDB.errors.
function ns.Safe(where, fn, ...)
  local ok, err = pcall(fn, ...)
  if not ok then ns.LogError(where, err) end
  return ok
end

-- One-shot timer that coalesces bursts: while a call for `key` is waiting, further calls are ignored.
-- The callback only does this addon's own bookkeeping (reading getters, writing IronvaultDB).
local waiting = {}
function ns.Debounce(key, delay, fn)
  if waiting[key] then return end
  if not (C_Timer and C_Timer.After) then
    ns.Safe(key, fn)
    return
  end
  waiting[key] = true
  C_Timer.After(delay, function()
    waiting[key] = nil
    ns.Safe(key, fn)
  end)
end

---------------------------------------------------------------------------------------------------
-- Error capture
---------------------------------------------------------------------------------------------------

local earlyErrors = {}

function ns.LogError(where, err)
  local msg = tostring(err)
  if #msg > 400 then msg = msg:sub(1, 400) end
  local entry = { t = ns.now(), where = tostring(where), msg = msg }
  local db = ns.db
  if not db then
    if #earlyErrors < 20 then earlyErrors[#earlyErrors + 1] = entry end
    return
  end
  local errors = db.errors
  errors[#errors + 1] = entry
  while #errors > MAX_ERRORS do table.remove(errors, 1) end
end

---------------------------------------------------------------------------------------------------
-- Event dispatcher: ONE unnamed hidden frame, every handler wrapped in pcall
---------------------------------------------------------------------------------------------------

local frame = CreateFrame("Frame")
local handlers = {}

-- ns.On(event, fn [, unit]): fn(event, ...) runs for the event. Unknown events are ignored quietly
-- (registering an event this client lacks raises an error, so it is wrapped in pcall).
function ns.On(event, fn, unit)
  local list = handlers[event]
  if not list then
    list = {}
    handlers[event] = list
    local ok, err
    if unit then
      ok, err = pcall(frame.RegisterUnitEvent, frame, event, unit)
    else
      ok, err = pcall(frame.RegisterEvent, frame, event)
    end
    -- An event this client doesn't have (Forever lacks CRAFT_SHOW, TRADE_SKILL_UPDATE, the bank-slot
    -- events ...) is expected and skipped silently; only another failure is logged.
    if not ok and not tostring(err):find("unknown event", 1, true) then
      ns.LogError("register " .. tostring(event), err)
    end
    ns.missingEvents = ns.missingEvents or {}
    if not ok then ns.missingEvents[event] = true end
  end
  list[#list + 1] = fn
end

frame:SetScript("OnEvent", function(_, event, ...)
  local list = handlers[event]
  if not list then return end
  -- Before the character is known only the two start-up events do anything.
  if not ns.char and event ~= "ADDON_LOADED" and event ~= "PLAYER_LOGIN" then return end
  for i = 1, #list do
    local ok, err = pcall(list[i], event, ...)
    if not ok then ns.LogError(event, err) end
  end
end)

-- ns.Hook(target, name, fn): a hooksecurefunc POST-hook. target is a table (for example
-- C_AuctionHouse) or nil for a global function. fn gets the same arguments as the original call
-- and may only read state and write IronvaultDB.
function ns.Hook(target, name, fn)
  local wrapped = function(...)
    if not ns.char then return end
    local ok, err = pcall(fn, ...)
    if not ok then ns.LogError("hook:" .. name, err) end
  end
  if target ~= nil then
    if type(target) == "table" and type(target[name]) == "function" then
      pcall(hooksecurefunc, target, name, wrapped)
    end
  elseif type(_G[name]) == "function" then
    pcall(hooksecurefunc, name, wrapped)
  end
end

---------------------------------------------------------------------------------------------------
-- Saved variable setup and pruning
---------------------------------------------------------------------------------------------------

local function InitDB()
  -- IronvaultDB is the single global of this addon (declared in the .toc as a SavedVariable).
  if type(IronvaultDB) ~= "table" then IronvaultDB = {} end
  local db = IronvaultDB
  db.schema = ns.SCHEMA
  db.version = ns.VERSION
  if type(db.errors) ~= "table" then db.errors = {} end
  if type(db.chars) ~= "table" then db.chars = {} end
  if type(db.items) ~= "table" then db.items = {} end
  if type(db.suffixes) ~= "table" then db.suffixes = {} end
  if type(db.merchants) ~= "table" then db.merchants = {} end
  if type(db.maps) ~= "table" then db.maps = {} end
  if type(db.events) ~= "table" then db.events = {} end
  if type(db.mail_seen) ~= "table" then db.mail_seen = {} end  -- signatures of AH mails already recorded
  if type(db.settings) ~= "table" then db.settings = {} end    -- Settings.lua, shared by all characters
  if type(db.ui) ~= "table" then db.ui = {} end                -- remembered state of the AH tabs
  if type(db.lists) ~= "table" then db.lists = {} end          -- the player's own shopping lists
  if type(db.recent) ~= "table" then db.recent = {} end        -- recent searches, newest first
  ns.db = db
  for i = 1, #earlyErrors do
    db.errors[#db.errors + 1] = earlyErrors[i]
  end
  earlyErrors = {}
  while #db.errors > MAX_ERRORS do table.remove(db.errors, 1) end
end

local function Prune(db)
  local now = ns.now()

  -- Drop events older than 60 days (in place, order kept).
  local events = db.events
  local cutoff = now - EVENT_KEEP
  local n, keep = #events, 0
  for i = 1, n do
    local e = events[i]
    if type(e) == "table" and (tonumber(e.t) or 0) >= cutoff then
      keep = keep + 1
      events[keep] = e
    end
  end
  for i = keep + 1, n do events[i] = nil end

  -- Drop mail signatures older than 35 days.
  local mailCutoff = now - MAIL_SEEN_KEEP
  for sig, list in pairs(db.mail_seen) do
    local kept = {}
    if type(list) == "table" then
      for _, entry in ipairs(list) do
        if type(entry) == "table" and (tonumber(entry.t) or 0) >= mailCutoff then
          kept[#kept + 1] = entry
        end
      end
    end
    if #kept == 0 then db.mail_seen[sig] = nil else db.mail_seen[sig] = kept end
  end

  while #db.errors > MAX_ERRORS do table.remove(db.errors, 1) end
end

---------------------------------------------------------------------------------------------------
-- The character record
---------------------------------------------------------------------------------------------------

local function IsForever()
  return WOW_PROJECT_ID == 18   -- the same test BagBrother uses for WoW: Forever
end

-- Display names. Forever names can have two parts (a first name and a surname).
-- BagBrother builds the full name on Forever as UnitFullName("player") -> name, surname.
local function UpdateNames(c)
  local name = ns.str(UnitName and UnitName("player"))
  if name then c.name = name end
  local full
  if UnitFullName then
    local ok, first, second = pcall(UnitFullName, "player")
    if ok and ns.str(first) and ns.str(second) and IsForever() then
      c.surname = second
      full = first .. " " .. second
    end
  end
  if not full and GetUnitName then
    local ok, got = pcall(GetUnitName, "player", false)
    if ok then full = ns.str(got) end
  end
  if not full and UnitPVPName then
    local ok, got = pcall(UnitPVPName, "player")
    if ok then full = ns.str(got) end
  end
  c.full = full or c.name
end

function ns.UpdateChar()
  local c = ns.char
  if not c then return end
  UpdateNames(c)
  if GetRealmName then c.realm = ns.str(GetRealmName()) or c.realm end
  if GetNormalizedRealmName then c.realm_norm = ns.str(GetNormalizedRealmName()) or c.realm_norm end
  if UnitFactionGroup then c.faction = ns.str((UnitFactionGroup("player"))) or c.faction end
  if UnitClass then c.class = ns.str((select(2, UnitClass("player")))) or c.class end
  if UnitRace then c.race = ns.str((UnitRace("player"))) or c.race end
  if UnitLevel then c.level = ns.num(UnitLevel("player")) or c.level end
end

-- The XP bar: the last good read of UnitXP / UnitXPMax, with the level it was read at (plain getters only).
-- They can read 0 at logout, and around PLAYER_LEVEL_UP the bar and the level can belong to different
-- levels, so an event takes the last good read, and only while the character is still at that level.
-- Read at login and on every PLAYER_XP_UPDATE (registered in Instances.lua).
function ns.ReadXP()
  local function get(fn)
    if type(fn) ~= "function" then return nil end
    local ok, v = pcall(fn, "player")
    if ok then return ns.num(v) end
    return nil
  end
  local v, m, lv = get(UnitXP), get(UnitXPMax), get(UnitLevel)
  if v and m and lv and m > 0 and lv > 0 and v >= 0 and v <= m then
    ns.xp = { xp = v, max = m, level = lv }
  end
end

-- Adds xp and xp_max to the event fields `ev` when the last read was at `level`; returns ev.
function ns.AddXP(ev, level)
  local r = ns.xp
  if r and level and r.level == level then ev.xp, ev.xp_max = r.xp, r.max end
  return ev
end

---------------------------------------------------------------------------------------------------
-- Writing events
---------------------------------------------------------------------------------------------------

-- ns.Add(kind, fields) appends an event with the common fields c, s, n, t, k and returns it.
-- The returned table lives in IronvaultDB, so later code may still add fields to it.
function ns.Add(kind, fields)
  local c = ns.char
  if not c then return nil end
  local ev = fields or {}
  c.seq = (c.seq or 0) + 1
  ev.c = ns.guid
  ev.s = c.session
  ev.n = c.seq
  ev.t = ns.now()
  ev.k = kind
  local events = ns.db.events
  events[#events + 1] = ev
  if not ns.db.first_event then ns.db.first_event = ev.t end
  return ev
end

-- Current map and position (x, y are 0-1000 integers). Any of them can be nil (instances).
function ns.Position()
  local map, x, y
  if C_Map and C_Map.GetBestMapForUnit then
    local ok, m = pcall(C_Map.GetBestMapForUnit, "player")
    if ok then map = ns.num(m) end
  end
  if map and C_Map.GetPlayerMapPosition then
    local ok, pos = pcall(C_Map.GetPlayerMapPosition, map, "player")
    if ok and type(pos) == "table" and pos.GetXY then
      local ok2, px, py = pcall(pos.GetXY, pos)
      px, py = ns.num(px), ns.num(py)
      if ok2 and px and py and (px > 0 or py > 0) then
        x, y = ns.round(px * 1000), ns.round(py * 1000)
      end
    end
  end
  if map and ns.NoteMap then ns.NoteMap(map) end
  return map, x, y
end

---------------------------------------------------------------------------------------------------
-- Interaction frames (money context)
---------------------------------------------------------------------------------------------------

ns.openHandlers = {}    -- ctx -> function run when that frame opens (set by other files)
ns.closeHandlers = {}   -- ctx -> function run when it closes
ns.bankOpen = false

local openCtx = {}      -- ctx -> sequence number while the frame is open
local closedAt = {}     -- ctx -> GetTime() of the last close
local openSeq = 0

function ns.FrameOpened(ctx)
  if ctx == "bank" then
    ns.bankOpen = true   -- not a money context, only tells the snapshots to read the bank
  else
    openSeq = openSeq + 1
    openCtx[ctx] = openSeq
  end
  local h = ns.openHandlers[ctx]
  if h then ns.Safe("open:" .. ctx, h) end
end

function ns.FrameClosed(ctx)
  local h = ns.closeHandlers[ctx]
  if h then ns.Safe("close:" .. ctx, h) end   -- runs while the old state is still readable
  if ctx == "bank" then
    ns.bankOpen = false
  else
    openCtx[ctx] = nil
    closedAt[ctx] = GetTime()
  end
end

function ns.IsOpen(ctx)
  if ctx == "bank" then return ns.bankOpen end
  return openCtx[ctx] ~= nil
end

-- merchant | mail | auction | trainer | taxi | quest | loot | trade | none
-- The most recently opened frame that is still open wins; otherwise a frame closed in the last
-- moment (turn-in money often arrives just after the quest frame closed).
function ns.CurrentContext()
  local best, bestSeq
  for ctx, seq in pairs(openCtx) do
    if not bestSeq or seq > bestSeq then best, bestSeq = ctx, seq end
  end
  if best then return best end
  local t = GetTime()
  local recent, recentT
  for ctx, ct in pairs(closedAt) do
    if t - ct <= CTX_GRACE and (not recentT or ct > recentT) then recent, recentT = ctx, ct end
  end
  return recent or "none"
end

-- Which frame the game's PlayerInteractionManager means (this client opens most windows that way).
local function InteractionContext(kind)
  local E = Enum and Enum.PlayerInteractionType
  if not E or kind == nil then return nil end
  if kind == E.Merchant then return "merchant" end
  if kind == E.MailInfo then return "mail" end
  if kind == E.Auctioneer then return "auction" end
  if kind == E.Trainer then return "trainer" end
  if kind == E.TaxiNode then return "taxi" end
  if kind == E.TradePartner then return "trade" end
  if kind == E.Banker then return "bank" end
  return nil
end

ns.On("PLAYER_INTERACTION_MANAGER_FRAME_SHOW", function(_, kind)
  local ctx = InteractionContext(ns.plain(kind))
  if ctx then ns.FrameOpened(ctx) end
end)
ns.On("PLAYER_INTERACTION_MANAGER_FRAME_HIDE", function(_, kind)
  local ctx = InteractionContext(ns.plain(kind))
  if ctx then ns.FrameClosed(ctx) end
end)

local FRAME_EVENTS = {
  { "MERCHANT_SHOW", "MERCHANT_CLOSED", "merchant" },
  { "MAIL_SHOW", "MAIL_CLOSED", "mail" },
  { "AUCTION_HOUSE_SHOW", "AUCTION_HOUSE_CLOSED", "auction" },
  { "TRAINER_SHOW", "TRAINER_CLOSED", "trainer" },
  { "TAXIMAP_OPENED", "TAXIMAP_CLOSED", "taxi" },
  { "LOOT_OPENED", "LOOT_CLOSED", "loot" },
  { "TRADE_SHOW", "TRADE_CLOSED", "trade" },
  { "BANKFRAME_OPENED", "BANKFRAME_CLOSED", "bank" },
}
for _, pair in ipairs(FRAME_EVENTS) do
  local openEvent, closeEvent, ctx = pair[1], pair[2], pair[3]
  ns.On(openEvent, function() ns.FrameOpened(ctx) end)
  ns.On(closeEvent, function() ns.FrameClosed(ctx) end)
end
-- Quest windows: several events open the context, QUEST_FINISHED closes it.
for _, e in ipairs({ "QUEST_DETAIL", "QUEST_PROGRESS", "QUEST_COMPLETE" }) do
  ns.On(e, function() ns.FrameOpened("quest") end)
end
ns.On("QUEST_FINISHED", function() ns.FrameClosed("quest") end)

---------------------------------------------------------------------------------------------------
-- Money: pending actions and PLAYER_MONEY
---------------------------------------------------------------------------------------------------

local pending = {}   -- { ev =, field =, kind =, gt = }

-- Remember that `ev` expects the next money loss (within 3 seconds) as ev[field].
function ns.AddPending(kind, ev, field)
  if not ev then return end
  pending[#pending + 1] = { kind = kind, ev = ev, field = field, gt = GetTime() }
  while #pending > 20 do table.remove(pending, 1) end
end

local function OnMoney()
  local c = ns.char
  local money = GetMoney()
  if not ns.moneyReady then
    ns.lastMoney = money   -- before PLAYER_ENTERING_WORLD the baseline is not trusted yet
    return
  end
  local delta = money - (ns.lastMoney or money)
  ns.lastMoney = money
  c.money = money
  c.money_t = ns.now()
  if delta == 0 then return end

  local gt = GetTime()
  local i = 1
  while i <= #pending do
    if gt - pending[i].gt > MONEY_PAIR_WINDOW then table.remove(pending, i) else i = i + 1 end
  end

  local ctx
  if delta < 0 and pending[1] then
    local p = table.remove(pending, 1)
    p.ev[p.field] = -delta
    if p.kind == "repair" then ctx = "repair" end
  end
  ns.Add("money", { delta = delta, money = money, ctx = ctx or ns.CurrentContext() })
end
ns.On("PLAYER_MONEY", OnMoney)

---------------------------------------------------------------------------------------------------
-- Files the game didn't load (see "Files" at the top)
---------------------------------------------------------------------------------------------------

-- Sets ns.missing to the files of ns.FILES that didn't load (generated files aside), or nil.
local function CheckFiles()
  local missing
  for _, f in ipairs(ns.FILES) do
    if not ns.loaded[f] and not ns.GENERATED[f] then
      missing = missing or {}
      missing[#missing + 1] = f
    end
  end
  ns.missing = missing
end

-- The addon's only chat output, in the player's own chat window (never sent anywhere). Three callers:
-- the restart notice below (2.4.0), AutoMerchant.lua's one line per merchant visit (2.5.0) and
-- RankBars.lua's one line per spell updated.
function ns.ChatLine(text)
  print("|cffff9933" .. tostring(text) .. "|r")
end

local told = false
local function TellRestart()
  if told or not ns.missing then return end
  told = true
  ns.LogError("files", "not loaded (restart needed): " .. table.concat(ns.missing, ", "))
  ns.ChatLine(ns.RESTART_TEXT .. ".")
end

---------------------------------------------------------------------------------------------------
-- Start-up and shut-down
---------------------------------------------------------------------------------------------------

ns.On("ADDON_LOADED", function(_, name)
  if name ~= addonName then return end
  CheckFiles()          -- every file of the addon has run by now
  InitDB()
end)

ns.On("PLAYER_LOGIN", function()
  if not ns.db then InitDB() end
  local db = ns.db
  ns.Safe("files", TellRestart)
  ns.guid = UnitGUID("player")
  if not ns.guid then return end
  local c = db.chars[ns.guid]
  if type(c) ~= "table" then
    c = { seq = 0 }
    db.chars[ns.guid] = c
  end
  c.seq = tonumber(c.seq) or 0
  c.session = ns.now()
  c.money = GetMoney()
  c.money_t = c.session
  ns.char = c
  ns.sessionStart = c.session
  ns.lastMoney = c.money
  ns.UpdateChar()
  Prune(db)
  if ns.OnLogin then ns.Safe("OnLogin", ns.OnLogin) end
end)

ns.On("PLAYER_ENTERING_WORLD", function(_, isInitialLogin, isReloadingUi)
  local c = ns.char
  ns.UpdateChar()
  local first = not ns.moneyReady
  ns.moneyReady = true
  ns.lastMoney = GetMoney()
  c.money = ns.lastMoney
  c.money_t = ns.now()
  if isInitialLogin or isReloadingUi or first then
    local map = ns.Position()
    ns.ReadXP()
    ns.Add("login", ns.AddXP({
      reload = isReloadingUi and true or false,
      money = ns.lastMoney,
      level = c.level,
      map = map,
    }, c.level))
  end
  if ns.OnEnterWorld then ns.Safe("OnEnterWorld", ns.OnEnterWorld) end
end)

-- PLAYER_LEVEL_UP's first argument is the new level (UnitLevel can still read the old one here).
-- The `level` event (2.2.1) gives the wealth chart an exact time for each level reached. No XP: the bar
-- may still be the old level's here.
ns.On("PLAYER_LEVEL_UP", function(_, level)
  ns.UpdateChar()
  local c = ns.char
  local lv = ns.num(level)
  if c and lv and (not c.level or lv > c.level) then c.level = lv end
  ns.Add("level", { level = lv or (c and c.level) })
end)

ns.On("PLAYER_LOGOUT", function()
  if ns.OnLogout then ns.Safe("OnLogout", ns.OnLogout) end
  -- The last money PLAYER_MONEY reported: GetMoney() itself can read 0 at logout.
  -- Level and XP: the last good reads (nothing is re-read at logout).
  local c = ns.char
  local level = c and c.level
  ns.Add("logout", ns.AddXP({
    money = ns.lastMoney or (c and c.money),
    played = ns.now() - (ns.sessionStart or ns.now()),
    level = level,
  }, level))
end)
