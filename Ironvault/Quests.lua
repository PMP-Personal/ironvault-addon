--[[
Ironvault - Quests.lua (2.2.0, docs/auction-ui-contracts.md section 11.2)

Which quests want an item, and where this character stands with each of them. Verdict.lua turns the answer
into "Quest: ..." reasons.

Two sources:
  1. The game's own quest log (plain getters): the item objectives of every quest in the log (by item id
     when the client gives one, else by the item name in the objective text), the item the quest tracker
     shows beside a quest, and the quest facts of the items in the bags (C_Container.GetContainerItemQuestInfo:
     an item of a quest in the log, or an item that starts a quest).
  2. QuestieDB (GPL-3.0), when it is installed, through its published contract API only
     (GetLibQuestieDB(6, addonName), docs/auction-ui-contracts.md 11.0): for an item, the quests related to
     it (Item.relatedQuests: quests that ask for it) and the quest it starts (Item.startQuest); for each such
     quest its objectives, the items it needs or hands out, its name, required level, races, classes,
     repeatable flag and the faction its quest givers are friendly to. Read only: nothing is registered, corrected or written into QuestieDB. Without it there
     are no quest reasons beyond the quest log.

  ns.Quests.HasDB()            true when QuestieDB answers (contract 6)
  ns.Quests.ForItem(id, name)  list of { id =, name =, status =, role =, level = }, strongest first
      status  "log"       in this character's quest log
              "open"      not done yet and open to this character (by the quest data; the chain before it
                          may still be ahead)
              "later"     open from a higher level: level = the required level
              "other"     only for other classes or races
              "past"      this character's level is above the quest's maximum
              "done"      completed (and not repeatable)
      role    "objective" asked for, "needed" needed to start or do it, "starts" starts the quest,
              "supplied"  handed over by the quest (only reported while the quest is in the log)
  ns.Quests.Invalidate()       the log changed (Verdict.lua calls it on QUEST_LOG_UPDATE and BAG_UPDATE_DELAYED)

SAFETY: plain getters only, within the rules in Core.lua. Nothing is selected in the quest log (no
SelectQuestLogEntry / SetSelectedQuest), nothing is requested, nothing is sent. Every QuestieDB call runs in
pcall; a failure turns QuestieDB off for the session and is logged once.
]]

local addonName, ns = ...
ns.loaded["Quests.lua"] = true

local Q = {}
ns.Quests = Q

local QUESTIEDB_CONTRACT = 6
local OBJECTIVE_ITEMS = 3          -- QuestieDB objectives: {creatures, objects, items, ...}
local SPECIAL_FLAG_REPEATABLE = 1

local type, pairs, ipairs, tonumber, pcall = type, pairs, ipairs, tonumber, pcall

---------------------------------------------------------------------------------------------------
-- QuestieDB
---------------------------------------------------------------------------------------------------

local lib            -- the library, false when missing or refused, nil until asked
local failed = false -- a call failed: QuestieDB is not used again this session
local why            -- why lib is false: "missing" (no QuestieDB addon) | "old" (it refused the contract) | "error"

local function DB()
  if lib ~= nil then return lib or nil end
  if not ns.char then return nil end          -- asked only after login, when every addon has loaded
  lib = false
  local get = GetLibQuestieDB
  if type(get) ~= "function" then
    why = "missing"            -- Questie alone doesn't provide it: QuestieDB is its own addon folder
  else
    -- No warning handler is passed: QuestieDB tells the player itself when one side is out of date.
    local ok, got = pcall(get, QUESTIEDB_CONTRACT, addonName)
    if ok and type(got) == "table" and type(got.Quest) == "table" and type(got.Item) == "table" then
      lib = got
    elseif not ok then
      why = "error"
      ns.LogError("QuestieDB", got)
    else
      why = "old"              -- nil, message: this QuestieDB release doesn't offer contract 6
    end
  end
  return lib or nil
end

-- One QuestieDB read: entity.Get(id, field) in pcall. nil on any failure.
local function Read(entity, id, field)
  local l = DB()
  if not l or failed then return nil end
  local e = l[entity]
  if type(e) ~= "table" or type(e.Get) ~= "function" then return nil end
  local ok, v = pcall(e.Get, id, field)
  if not ok then
    failed = true
    ns.LogError("QuestieDB read", v)
    return nil
  end
  return v
end

function Q.HasDB()
  return DB() ~= nil and not failed
end

-- Why quests can't be looked up, in words for a tooltip, or nil when QuestieDB answers.
function Q.DBProblem()
  if Q.HasDB() then return nil end
  if failed or why == "error" then return "QuestieDB gave an error, so its quest isn't known until you /reload" end
  if why == "old" then return "QuestieDB is too old for Ironvault: update the QuestieDB addon to see its quest" end
  return "install the QuestieDB addon (Questie's database, its own download) to see its quest"
end

local function Contains(list, id)
  if type(list) ~= "table" then return false end
  for _, v in ipairs(list) do
    local x = type(v) == "table" and v[1] or v
    if x == id then return true end
  end
  return false
end

-- "A" or "H" when every quest giver NPC QuestieDB names for the quest is friendly to that faction only
-- (many quests have no race mask and are one faction's only through who gives them), else nil.
local function GiverFaction(questID)
  local by = Read("Quest", questID, "startedBy")
  local npcs = type(by) == "table" and by[1] or nil
  if type(npcs) ~= "table" or #npcs == 0 then return nil end
  local only
  for _, npc in ipairs(npcs) do
    local f = Read("Npc", npc, "friendlyToFaction")
    if f ~= "A" and f ~= "H" then return nil end      -- both factions, or not known
    if only and only ~= f then return nil end
    only = f
  end
  return only
end

-- Facts of one quest that don't change in a session, or false when QuestieDB doesn't know it.
local questFacts = {}

local function QuestFacts(questID)
  local f = questFacts[questID]
  if f ~= nil then return f or nil end
  local name = Read("Quest", questID, "name")
  if type(name) ~= "string" or name == "" then
    questFacts[questID] = false
    return nil
  end
  local special = tonumber(Read("Quest", questID, "specialFlags")) or 0
  f = {
    name = name,
    level = tonumber(Read("Quest", questID, "requiredLevel")) or 0,
    maxLevel = tonumber(Read("Quest", questID, "requiredMaxLevel")) or 0,
    races = tonumber(Read("Quest", questID, "requiredRaces")) or 0,
    classes = tonumber(Read("Quest", questID, "requiredClasses")) or 0,
    repeatable = special % (2 * SPECIAL_FLAG_REPEATABLE) >= SPECIAL_FLAG_REPEATABLE,
    objectives = Read("Quest", questID, "objectives"),
    needed = Read("Quest", questID, "requiredSourceItems"),
    supplied = tonumber(Read("Quest", questID, "sourceItemId")),
    faction = GiverFaction(questID),
  }
  questFacts[questID] = f
  return f
end

-- The quests QuestieDB links to an item: { [questID] = role }. Cached for the session.
local itemQuests = {}

local function DBQuestsFor(itemID)
  local found = itemQuests[itemID]
  if found ~= nil then return found end
  if not ns.char then return {} end      -- before login QuestieDB isn't asked (and nothing is cached)
  found = {}
  if Q.HasDB() then
    local related = Read("Item", itemID, "relatedQuests")
    if type(related) == "table" then
      for _, questID in ipairs(related) do
        questID = tonumber(questID)
        local f = questID and QuestFacts(questID)
        if f then
          -- QuestieDB relates a quest to the items it asks for; the other roles are checked by name.
          local items = type(f.objectives) == "table" and f.objectives[OBJECTIVE_ITEMS] or nil
          local role = "objective"
          if not Contains(items, itemID) then
            if Contains(f.needed, itemID) then
              role = "needed"
            elseif f.supplied == itemID then
              role = "supplied"
            end
          end
          found[questID] = role
        end
      end
    end
    local starts = tonumber(Read("Item", itemID, "startQuest"))
    if starts and starts > 0 and QuestFacts(starts) then found[starts] = "starts" end
  end
  itemQuests[itemID] = found
  return found
end

---------------------------------------------------------------------------------------------------
-- The game's quest log and the quest facts of the bag items (rebuilt lazily after Invalidate)
---------------------------------------------------------------------------------------------------

local log              -- nil when it has to be read again
-- log = { quests = { [questID] = { title =, level = } }, byItem = { [itemID] = { [questID] = role } },
--         byName = { [item name] = { [questID] = true } }, starters = { [itemID] = questID } }

-- "Linen Cloth: 3/8" or "3/8 Linen Cloth" -> "Linen Cloth"
local function ObjectiveItemName(text)
  if type(text) ~= "string" then return nil end
  local name = text:match("^(.-)%s*:%s*%d+%s*/%s*%d+%s*$") or text:match("^%d+%s*/%s*%d+%s+(.-)%s*$")
  if name then name = name:match("^%s*(.-)%s*$") end
  if name == "" then return nil end
  return name
end

local function LogEntry(index)
  if C_QuestLog and C_QuestLog.GetInfo then
    local ok, info = pcall(C_QuestLog.GetInfo, index)
    if ok and type(info) == "table" then
      if info.isHeader then return nil end
      return ns.num(info.questID), ns.str(info.title), ns.num(info.level)
    end
    return nil
  end
  if GetQuestLogTitle then
    local ok, title, level, _, isHeader, _, _, _, questID = pcall(GetQuestLogTitle, index)
    if ok and not isHeader then return ns.num(questID), ns.str(title), ns.num(level) end
  end
  return nil
end

local function NumLogEntries()
  local fn = (C_QuestLog and C_QuestLog.GetNumQuestLogEntries) or GetNumQuestLogEntries
  if not fn then return 0 end
  local ok, n = pcall(fn)
  return (ok and ns.num(n)) or 0
end

local function AddLog(map, key, questID, role)
  if key == nil then return end
  local m = map[key]
  if not m then
    m = {}
    map[key] = m
  end
  m[questID] = role
end

local function ReadLog()
  local L = { quests = {}, byItem = {}, byName = {}, starters = {} }
  for index = 1, NumLogEntries() do
    local questID, title, level = LogEntry(index)
    if questID and questID > 0 then
      L.quests[questID] = { title = title, level = level }
      -- The item the quest tracker shows a button for: the quest's own item to use.
      if GetQuestLogSpecialItemInfo then
        local ok, link = pcall(GetQuestLogSpecialItemInfo, index)
        local id = ok and ns.LinkItemID(ns.str(link))
        if id then AddLog(L.byItem, id, questID, "supplied") end
      end
      if C_QuestLog and C_QuestLog.GetQuestObjectives then
        local ok, objectives = pcall(C_QuestLog.GetQuestObjectives, questID)
        if ok and type(objectives) == "table" then
          for _, o in ipairs(objectives) do
            -- Finished objectives count too: the items are still to be handed in.
            if type(o) == "table" and o.type == "item" then
              local id = ns.num(o.itemID)
              if id and id > 0 then
                AddLog(L.byItem, id, questID, "objective")
              else
                AddLog(L.byName, ObjectiveItemName(ns.str(o.text)), questID, true)
              end
            end
          end
        end
      end
    end
  end

  -- The bags: what the game says about each item's quest.
  local qinfo = C_Container and C_Container.GetContainerItemQuestInfo
  local slots = C_Container and C_Container.GetContainerNumSlots
  if qinfo and slots and ns.ContainerInfo then
    local first = BACKPACK_CONTAINER or 0
    local last = NUM_TOTAL_EQUIPPED_BAG_SLOTS or NUM_BAG_SLOTS or 4
    for bag = first, last do
      local okN, n = pcall(slots, bag)
      n = okN and ns.num(n) or 0
      for slot = 1, n do
        local ok, q = pcall(qinfo, bag, slot)
        local questID = ok and type(q) == "table" and ns.num(q.questID) or nil
        if questID and questID > 0 then
          local info = ns.ContainerInfo(bag, slot)
          local id = info and ns.num(info.itemID)
          if id then
            if q.isActive then
              AddLog(L.byItem, id, questID, "objective")
            else
              L.starters[id] = questID
            end
          end
        end
      end
    end
  end
  return L
end

local function Log()
  if not log then
    local ok, L = pcall(ReadLog)
    if ok then
      log = L
    else
      ns.LogError("quest log", L)
      log = { quests = {}, byItem = {}, byName = {}, starters = {} }
    end
  end
  return log
end

function Q.Invalidate()
  log = nil
end

---------------------------------------------------------------------------------------------------
-- This character
---------------------------------------------------------------------------------------------------

local function Flag(mask, bit)
  return mask % (2 * bit) >= bit       -- arithmetic: Forever's race masks go past 32 bits
end

-- true when the quest's race or class mask, or its quest givers' faction, leaves this character out.
local function Restricted(f)
  if f.faction then
    local mine = UnitFactionGroup and UnitFactionGroup("player")
    mine = (mine == "Alliance" and "A") or (mine == "Horde" and "H") or nil
    if mine and mine ~= f.faction then return true end
  end
  if f.classes > 0 then
    local _, token, classID = UnitClass("player")
    local enum = lib and type(lib.Enum) == "table" and type(lib.Enum.classKeys) == "table" and lib.Enum.classKeys or nil
    local bit = enum and tonumber(enum[token or ""])
    if not bit and tonumber(classID) and classID > 0 then bit = 2 ^ (classID - 1) end
    if bit and bit > 0 and not Flag(f.classes, bit) then return true end
  end
  if f.races > 0 then
    local _, _, raceID = UnitRace("player")
    local enum = lib and type(lib.Enum) == "table" and lib.Enum or nil
    local bit = enum and type(enum.raceMaskById) == "table" and tonumber(enum.raceMaskById[raceID or 0]) or nil
    if bit and bit > 0 then
      if not Flag(f.races, bit) then return true end
    else
      -- A race the data doesn't know: go by the faction masks, else assume it is open.
      local masks = enum and type(enum.factionRaceMasks) == "table" and enum.factionRaceMasks or nil
      local faction = UnitFactionGroup and UnitFactionGroup("player")
      local other = (faction == "Alliance" and "Horde") or (faction == "Horde" and "Alliance") or nil
      if masks and other and tonumber(masks[other]) == f.races then return true end
    end
  end
  return false
end

local function OnQuest(questID, L)
  if L.quests[questID] then return true end
  if C_QuestLog and C_QuestLog.IsOnQuest then
    local ok, v = pcall(C_QuestLog.IsOnQuest, questID)
    if ok and v then return true end
  end
  return false
end

local function Done(questID)
  local fn = (C_QuestLog and C_QuestLog.IsQuestFlaggedCompleted) or IsQuestFlaggedCompleted
  if not fn then return false end
  local ok, v = pcall(fn, questID)
  return ok and v == true
end

local function Title(questID, L)
  local f = QuestFacts(questID)
  if f then return f.name end
  local inLog = L.quests[questID]
  if inLog and inLog.title then return inLog.title end
  if C_QuestLog and C_QuestLog.GetTitleForQuestID then
    local ok, t = pcall(C_QuestLog.GetTitleForQuestID, questID)
    if ok and ns.str(t) then return t end
  end
  return "quest " .. questID
end

local ORDER = { log = 1, open = 2, later = 3, other = 4, past = 5, done = 6 }

-- Where this character stands with one quest, or nil when it doesn't count (a supplied item outside the log).
local function Status(questID, role, L, myLevel)
  if OnQuest(questID, L) then return "log" end
  if role == "supplied" then return nil end
  local f = QuestFacts(questID)
  if f and Restricted(f) then return "other" end
  local done = Done(questID)
  if done and not (f and f.repeatable and role ~= "starts") then return "done" end
  if f and f.maxLevel > 0 and myLevel > f.maxLevel then return "past" end
  if f and f.level > myLevel then return "later", f.level end
  return "open"
end

-- The quests that want an item, strongest first. name (optional) is the item's name, for quest log
-- objectives that name their item only by name.
function Q.ForItem(itemID, name)
  itemID = tonumber(itemID)
  if not itemID then return {} end
  local L = Log()
  local roles = {}
  for questID, role in pairs(DBQuestsFor(itemID)) do roles[questID] = role end
  local fromLog = L.byItem[itemID]
  if fromLog then
    for questID, role in pairs(fromLog) do roles[questID] = roles[questID] or role end
  end
  if name and L.byName[name] then
    for questID in pairs(L.byName[name]) do roles[questID] = roles[questID] or "objective" end
  end
  local starter = L.starters[itemID]
  if starter then roles[starter] = "starts" end

  local myLevel = (UnitLevel and ns.num(UnitLevel("player"))) or 1
  local list = {}
  for questID, role in pairs(roles) do
    local status, level = Status(questID, role, L, myLevel)
    if status then
      list[#list + 1] = { id = questID, name = Title(questID, L), status = status, role = role, level = level }
    end
  end
  table.sort(list, function(a, b)
    local oa, ob = ORDER[a.status], ORDER[b.status]
    if oa ~= ob then return oa < ob end
    if (a.level or 0) ~= (b.level or 0) then return (a.level or 0) < (b.level or 0) end
    return a.id < b.id
  end)
  return list
end
