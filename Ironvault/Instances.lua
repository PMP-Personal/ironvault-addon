--[[
Ironvault - Instances.lua (2.3.0)

Dungeons, raids and other milestones (docs/auction-ui-contracts.md sections 13.1 and 13.3):

  inst_enter / inst_leave  the player enters or leaves an instance (dungeon, raid, battleground ...)
  encounter                a boss encounter ends (ENCOUNTER_END: kill or wipe)
  boss_kill                BOSS_KILL, only while ENCOUNTER_END has not been seen this session (fallback)
  death                    PLAYER_DEAD, anywhere
  rep                      a reputation standing rises (Friendly -> Honored ...)

Passive only: plain events and plain getters (IsInInstance, GetInstanceInfo, UnitXP, UnitXPMax,
GetNumGroupMembers, the reputation list as it is shown). No combat log, nothing about other players (the
group size is a count), and the reputation list is never expanded or collapsed. Nothing here acts.

The current instance is kept in IronvaultDB.chars[guid].instance so a /reload or a crash inside does not
start a second run:
  { inst = instanceID, name = "...", t = enter time, seen = last time we knew the player was inside,
    closed = true after a logout leave, ghost = time the player walked out as a ghost }
Rules:
  * Login (or /reload) inside the same instance, last seen at most 2 hours ago: the run goes on, no event.
  * A logout (and a /reload, which also fires PLAYER_LOGOUT) inside writes inst_leave with logout = true and
    keeps the record. If the player comes back inside within 2 hours the run goes on and a later inst_leave
    follows: a run ends at its LAST inst_leave before the next inst_enter.
  * Login outside (or in another instance) with a record no leave was written for (a crash or disconnect):
    inst_leave with late = true (time unknown: the login time; `seen` = last time known inside).
  * Released after a death, the player's ghost appears outside: the leave waits. Back inside the same
    instance the run goes on; revived outside, the inst_leave is written then (ghost = true, `secs` up to
    the moment the ghost walked out).
]]

local addonName, ns = ...
ns.loaded["Instances.lua"] = true

local STALE = 2 * 3600       -- a stored instance last seen longer ago than this is a new run at login

local firstPEW = true        -- the first PLAYER_ENTERING_WORLD of this load (login or /reload)
local encounterSeen = false  -- ENCOUNTER_START or ENCOUNTER_END fired this session
local encounter              -- { id =, t = } of the encounter in progress
local xp, xpMax              -- last plain read of UnitXP / UnitXPMax (they can read 0 at logout)

---------------------------------------------------------------------------------------------------
-- Getters
---------------------------------------------------------------------------------------------------

local function Get(fn, ...)
  if type(fn) ~= "function" then return nil end
  local ok, v = pcall(fn, ...)
  if ok then return ns.plain(v) end
  return nil
end

local function ReadXP()
  local v, m = ns.num(Get(UnitXP, "player")), ns.num(Get(UnitXPMax, "player"))
  if v and m and m > 0 then xp, xpMax = v, m end
end

local function IsDead()
  return Get(UnitIsDeadOrGhost, "player") == true
end

-- Where the player is: a table for an instance, false outside, nil when the game can't tell yet.
local function Here()
  if not IsInInstance then return nil end
  local ok, inside, itype = pcall(IsInInstance)
  if not ok then return nil end
  inside = ns.plain(inside)
  if not inside then return false end
  local info = { itype = ns.str(itype) }
  if GetInstanceInfo then
    local ok2, name, instanceType, diff, diffName, maxPlayers, _, _, instID = pcall(GetInstanceInfo)
    if ok2 then
      info.name = ns.str(name)
      info.itype = ns.str(instanceType) or info.itype
      info.diff = ns.num(diff)
      info.diff_name = ns.str(diffName)
      info.max = ns.num(maxPlayers)
      info.inst = ns.num(instID)
    end
  end
  if info.itype == "none" then return false end
  info.key = info.inst or info.name
  if not info.key then return nil end
  return info
end

local function SameRun(rec, here)
  if not (rec and here) then return false end
  if rec.inst and here.inst then return rec.inst == here.inst end
  return rec.name ~= nil and rec.name == here.name
end

-- Level, XP and money, shared by inst_enter and inst_leave. At logout nothing is re-read.
local function Snapshot(ev, reread)
  local c = ns.char
  if reread then ReadXP() end
  ev.level = c.level
  ev.xp, ev.xp_max = xp, xpMax
  ev.money = ns.lastMoney or c.money
  return ev
end

---------------------------------------------------------------------------------------------------
-- Entering and leaving
---------------------------------------------------------------------------------------------------

-- Writes the inst_leave for the stored record. how: nil (normal), "late" or "logout".
local function Leave(rec, how)
  local now = ns.now()
  local ev = { inst = rec.inst, name = rec.name }
  local until_ = rec.ghost or (how ~= "late" and now) or nil
  if rec.t and until_ then ev.secs = math.max(0, until_ - rec.t) end
  if how == "late" then
    ev.late = true
    ev.seen = rec.seen
  elseif how == "logout" then
    ev.logout = true
  end
  if rec.ghost then ev.ghost = true end
  ns.Add("inst_leave", Snapshot(ev, how == nil))
end

local function Enter(here, reload)
  local c = ns.char
  local now = ns.now()
  ReadXP()
  local group = ns.num(Get(GetNumGroupMembers)) or 0
  ns.Add("inst_enter", Snapshot({
    name = here.name, inst = here.inst, itype = here.itype, diff = here.diff, diff_name = here.diff_name,
    max = here.max, group = group, reload = reload or nil,
  }, false))
  c.instance = { inst = here.inst, name = here.name, t = now, seen = now }
end

-- PLAYER_ENTERING_WORLD and ZONE_CHANGED_NEW_AREA. login = the first PLAYER_ENTERING_WORLD of this load.
-- Returns false when the game can't tell yet where the player is (a later zone event decides).
local function Check(login, reload)
  local c = ns.char
  local here = Here()
  if here == nil then return false end
  local rec = c.instance
  if type(rec) ~= "table" then rec = nil end
  local now = ns.now()

  if here then
    if rec and SameRun(rec, here) then
      local fresh = now - (tonumber(rec.seen) or tonumber(rec.t) or 0) <= STALE
      if not login or fresh then
        -- Still the same run (a zone change inside, a /reload, a crash, a ghost back inside).
        rec.seen, rec.closed, rec.ghost = now, nil, nil
        return true
      end
    end
    if rec and not rec.closed then Leave(rec, login and "late" or nil) end
    c.instance = nil
    Enter(here, reload)
    return true
  end

  -- Outside.
  if not rec then return true end
  if rec.closed then
    c.instance = nil                  -- its leave was written at logout
  elseif login then
    Leave(rec, "late")
    c.instance = nil
  elseif IsDead() then
    rec.ghost = rec.ghost or now      -- released: the leave waits for the revive or the way back in
    rec.seen = now
  else
    Leave(rec, nil)
    c.instance = nil
  end
  return true
end

-- A login whose PLAYER_ENTERING_WORLD couldn't tell where the player is stays a login for the next check.
local loginPending, reloadPending = false, nil

ns.On("PLAYER_ENTERING_WORLD", function(_, isInitialLogin, isReloadingUi)
  ReadXP()
  if firstPEW or isInitialLogin or isReloadingUi then
    loginPending, reloadPending = true, isReloadingUi and true or nil
  end
  firstPEW = false
  if Check(loginPending, reloadPending) then loginPending, reloadPending = false, nil end
end)

ns.On("ZONE_CHANGED_NEW_AREA", function()
  if firstPEW then return end         -- before the login's PLAYER_ENTERING_WORLD: that one decides
  if Check(loginPending, reloadPending) then loginPending, reloadPending = false, nil end
end)

-- A ghost that walked out of an instance and is revived outside: the run ends now.
local function Revived()
  local c = ns.char
  local rec = c.instance
  if type(rec) ~= "table" or not rec.ghost or rec.closed or IsDead() then return end
  if Here() ~= false then return end
  Leave(rec, nil)
  c.instance = nil
end
ns.On("PLAYER_UNGHOST", Revived)
ns.On("PLAYER_ALIVE", Revived)

ns.On("PLAYER_XP_UPDATE", function() ReadXP() end)

-- Logout (and /reload): the inst_leave is written before Core.lua's `logout` event, so the chained
-- ns.OnLogout of State.lua runs first and this second.
local function LogoutInside()
  local c = ns.char
  local rec = c and c.instance
  if type(rec) ~= "table" or rec.closed then return end
  Leave(rec, "logout")
  rec.closed = true
  rec.seen = ns.now()
end

local stateLogout = ns.OnLogout
function ns.OnLogout()
  if stateLogout then ns.Safe("OnLogout", stateLogout) end
  ns.Safe("OnLogout:instance", LogoutInside)
end

---------------------------------------------------------------------------------------------------
-- Encounters and deaths
---------------------------------------------------------------------------------------------------

local function CurrentInst()
  local here = Here()
  if here then
    local rec = ns.char.instance
    if type(rec) == "table" and SameRun(rec, here) then rec.seen = ns.now() end
    return here.inst
  end
  return nil
end

-- ENCOUNTER_START: encounterID, encounterName, difficultyID, groupSize
ns.On("ENCOUNTER_START", function(_, id)
  encounterSeen = true
  encounter = { id = ns.num(id), t = ns.now() }
end)

-- ENCOUNTER_END: encounterID, encounterName, difficultyID, groupSize, success (1 kill, 0 wipe)
ns.On("ENCOUNTER_END", function(_, id, name, diff, groupSize, success)
  encounterSeen = true
  id = ns.num(id)
  success = ns.plain(success)
  local ev = {
    id = id, name = ns.str(name), diff = ns.num(diff), group = ns.num(groupSize),
    ok = (success == 1 or success == true) and 1 or 0, inst = CurrentInst(),
  }
  if encounter and encounter.id == id and encounter.t then ev.secs = math.max(0, ns.now() - encounter.t) end
  encounter = nil
  ns.Add("encounter", ev)
end)

-- BOSS_KILL: encounterID, encounterName. Only a fallback for a client whose encounters never fire.
ns.On("BOSS_KILL", function(_, id, name)
  if encounterSeen then return end
  ns.Add("boss_kill", { id = ns.num(id), name = ns.str(name), inst = CurrentInst() })
end)

ns.On("PLAYER_DEAD", function()
  local map = ns.Position()
  ns.Add("death", { inst = CurrentInst(), map = map })
end)

---------------------------------------------------------------------------------------------------
-- Reputation standings (13.3): a `rep` event when a faction's standing rises
---------------------------------------------------------------------------------------------------

local repPrimed = false   -- the first scan after login (or /reload) only fills chars[guid].rep

local function StandingName(standing)
  if not standing then return nil end
  local key = "FACTION_STANDING_LABEL" .. standing
  local sex = ns.num(Get(UnitSex, "player"))
  if GetText and sex then
    local ok, text = pcall(GetText, key, sex)
    if ok and ns.str(text) then return text end
  end
  return ns.str(_G[key])
end

-- Reads the reputation list as the player has it (collapsed groups stay collapsed, their factions
-- unread): { {id =, name =, standing =}, ... }, headers skipped.
local function ReadFactions()
  local out = {}
  local CR = C_Reputation
  if CR and CR.GetNumFactions and CR.GetFactionDataByIndex then
    local n = ns.num(Get(CR.GetNumFactions)) or 0
    for i = 1, n do
      local ok, d = pcall(CR.GetFactionDataByIndex, i)
      if ok and type(d) == "table" and not ns.plain(d.isHeader) then
        local id, standing = ns.num(d.factionID), ns.num(d.reaction)
        if id and standing then out[#out + 1] = { id = id, name = ns.str(d.name), standing = standing } end
      end
    end
    return out
  end
  if not (GetNumFactions and GetFactionInfo) then return out end
  local n = ns.num(Get(GetNumFactions)) or 0
  for i = 1, n do
    -- name, description, standingID, barMin, barMax, barValue, atWarWith, canToggleAtWar, isHeader,
    -- isCollapsed, hasRep, isWatched, isChild, factionID
    local ok, name, _, standing, _, _, _, _, _, isHeader, _, _, _, _, id = pcall(GetFactionInfo, i)
    if ok and not ns.plain(isHeader) then
      id, standing = ns.num(id), ns.num(standing)
      if id and standing then out[#out + 1] = { id = id, name = ns.str(name), standing = standing } end
    end
  end
  return out
end

local function ScanRep()
  local c = ns.char
  if type(c.rep) ~= "table" then c.rep = {} end
  local list = ReadFactions()
  if #list == 0 then return end       -- not loaded yet: the next UPDATE_FACTION primes
  local stored = c.rep
  for _, f in ipairs(list) do
    local old = tonumber(stored[f.id])
    if repPrimed and old and f.standing > old then
      ns.Add("rep", { faction = f.id, name = f.name, standing = f.standing,
                      standing_name = StandingName(f.standing) })
    end
    stored[f.id] = f.standing
  end
  repPrimed = true
end

ns.On("PLAYER_ENTERING_WORLD", function() ScanRep() end)
ns.On("UPDATE_FACTION", function() ScanRep() end)
