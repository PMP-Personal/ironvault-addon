--[[
Ironvault - State.lua

Reads and stores the CURRENT STATE of the character: item facts, random suffix names, map names,
bags / bank / mail / equipped items, professions, recipes, trainer lists, merchant inventories and
the owned auctions the Blizzard UI already fetched.

Everything here only calls plain getter functions. Nothing is requested from the server, nothing is
acted upon (see the safety rules at the top of Core.lua).
]]

local addonName, ns = ...
ns.loaded["State.lua"] = true

local ITEM_REFRESH = 7 * 86400     -- an item's facts are re-read when older than this
local ITEM_RETRY = 30              -- seconds before an uncached item is looked at again
local MAIL_LIFE = 30 * 86400       -- assumed lifetime of an AH mail (used to estimate "sent")

---------------------------------------------------------------------------------------------------
-- Small shared helpers
---------------------------------------------------------------------------------------------------

-- true when an optional game function exists and says yes
local function Says(fn, ...)
  if type(fn) ~= "function" then return false end
  local ok, v = pcall(fn, ...)
  return ok and v == true
end

-- A list that adds up item counts. Plain items are merged by item id; items with a random suffix are
-- merged by their link and keep it (so the reader sees the suffix).
local function NewTally()
  return { map = {}, list = {} }
end

local function TallyAdd(tally, id, count, link)
  local suffix = ns.LinkSuffix(link)
  local key = id
  if suffix ~= 0 then key = link end
  local e = tally.map[key]
  if not e then
    e = { id = id, count = 0 }
    if suffix ~= 0 then e.link = link end
    tally.map[key] = e
    tally.list[#tally.list + 1] = e
  end
  e.count = e.count + count
end

local function TallySorted(tally)
  table.sort(tally.list, function(a, b)
    if a.id ~= b.id then return a.id < b.id end
    return (a.link or "") < (b.link or "")
  end)
  return tally.list
end

---------------------------------------------------------------------------------------------------
-- Items, random suffixes and maps
---------------------------------------------------------------------------------------------------

-- C_Item.GetItemInfo returns (name, link, quality, itemLevel, minLevel, type, subType, stackCount,
-- equipLoc, texture, sellPrice, classID, subclassID, ...). Forever has no global GetItemInfo
-- (RXPProfessions found that); the global is only a fallback.
local function GetItemInfoValues(idOrLink)
  local fn = (C_Item and C_Item.GetItemInfo) or GetItemInfo
  if not fn then return nil end
  local r = { pcall(fn, idOrLink) }
  if not r[1] or type(r[2]) ~= "string" then return nil end   -- not cached yet: nothing is requested
  return r
end

-- Random suffix names. The suffix id comes from the 7th field after "item:" in the link (see
-- ns.LinkSuffix in Core.lua). Key "<itemID>:<suffixID>", value { name = full name, base = base name }.
local function NoteSuffix(id, link)
  local suffix = ns.LinkSuffix(link)
  if suffix == 0 then return end
  local key = id .. ":" .. suffix
  local rec = ns.db.suffixes[key]
  if rec and rec.base then return end
  local full = ns.str(link:match("%[(.-)%]"))
  if not full then return end
  local base
  local item = ns.db.items[id]
  if item and item.name then
    base = item.name
  else
    local r = GetItemInfoValues(id)
    if r then base = ns.str(r[2]) end
  end
  ns.db.suffixes[key] = { name = full, base = base, t = ns.now() }
end

local triedAt = {}   -- id -> GetTime() of the last attempt

-- Stores the facts of an item once (and again when older than 7 days). If the client has no info
-- cached yet, nothing happens and the next sighting of the item tries again.
function ns.NoteItem(id, link)
  id = ns.num(id)
  if not id or id <= 0 then return end
  if link then NoteSuffix(id, link) end
  local now = ns.now()
  local rec = ns.db.items[id]
  if rec and now - (rec.t or 0) < ITEM_REFRESH then return end
  local gt = GetTime()
  if triedAt[id] and gt - triedAt[id] < ITEM_RETRY then return end
  triedAt[id] = gt
  local r = GetItemInfoValues(id)
  if not r then return end
  ns.db.items[id] = {
    name = ns.str(r[2]),
    sell = ns.num(r[12]) or 0,
    class = ns.num(r[13]),
    subclass = ns.num(r[14]),
    ilvl = ns.num(r[5]),
    req = ns.num(r[6]) or 0,
    stack = ns.num(r[9]),
    quality = ns.num(r[4]),
    t = now,
  }
end

-- Map names, stored once.
function ns.NoteMap(mapID)
  if not mapID or not ns.db or ns.db.maps[mapID] then return end
  if not (C_Map and C_Map.GetMapInfo) then return end
  local ok, info = pcall(C_Map.GetMapInfo, mapID)
  if ok and type(info) == "table" and ns.str(info.name) then
    ns.db.maps[mapID] = { name = info.name, parent = ns.num(info.parentMapID), t = ns.now() }
  end
end

---------------------------------------------------------------------------------------------------
-- Bags, bank, equipped items
---------------------------------------------------------------------------------------------------

local function ContainerInfo(bag, slot)
  local fn = C_Container and C_Container.GetContainerItemInfo
  if not fn then return nil end
  local ok, info = pcall(fn, bag, slot)
  if ok and type(info) == "table" then return info end
  return nil
end
ns.ContainerInfo = ContainerInfo

local function NumSlots(bag)
  local fn = C_Container and C_Container.GetContainerNumSlots
  if not fn then return 0 end
  local ok, n = pcall(fn, bag)
  n = ok and ns.num(n) or 0
  return n
end

local function InventoryBagIds()
  local ids = {}
  local first = BACKPACK_CONTAINER or 0
  local last = NUM_TOTAL_EQUIPPED_BAG_SLOTS or NUM_BAG_SLOTS or 4
  for bag = first, last do ids[#ids + 1] = bag end
  return ids
end

-- The bank: the main bank container, the bank bags that follow the character's bags, the reagent bank.
local function BankBagIds()
  local ids, seen = {}, {}
  local function add(bag)
    if bag ~= nil and not seen[bag] then
      seen[bag] = true
      ids[#ids + 1] = bag
    end
  end
  add(BANK_CONTAINER)
  local last = NUM_TOTAL_EQUIPPED_BAG_SLOTS or NUM_BAG_SLOTS or 4
  local count = NUM_BANKBAGSLOTS
  if not count and Constants and Constants.InventoryConstants then
    count = Constants.InventoryConstants.NumCharacterBankSlots
  end
  for bag = last + 1, last + (count or 0) do add(bag) end
  add(REAGENTBANK_CONTAINER)
  return ids
end

-- Reads a list of bag ids. slotCache (optional) receives "bag:slot" -> {id, count, link, noValue}.
local function ScanContainers(ids, slotCache)
  local tally = NewTally()
  local slots = 0
  for _, bag in ipairs(ids) do
    local n = NumSlots(bag)
    slots = slots + n
    for slot = 1, n do
      local info = ContainerInfo(bag, slot)
      local id = info and ns.num(info.itemID)
      if id then
        local count = ns.num(info.stackCount) or 1
        local link = ns.str(info.hyperlink)
        ns.NoteItem(id, link)
        TallyAdd(tally, id, count, link)
        if slotCache then
          slotCache[bag .. ":" .. slot] = {
            id = id, count = count, link = link, noValue = info.hasNoValue and true or false,
          }
        end
      end
    end
  end
  return TallySorted(tally), slots
end

ns.slots = {}   -- "bag:slot" -> item, from the last bag snapshot (fallback for vendor sales)

local function SnapshotBags()
  local c = ns.char
  if not c then return end
  local slotCache = {}
  local items, slots = ScanContainers(InventoryBagIds(), slotCache)
  if slots > 0 then
    c.bags = { t = ns.now(), items = items }
    ns.slots = slotCache
  end
end

local function SnapshotBank()
  local c = ns.char
  if not c or not ns.bankOpen then return end
  local items, slots = ScanContainers(BankBagIds(), nil)
  if slots > 0 then
    c.bank = { t = ns.now(), items = items }
  end
end

local function SnapshotEquipped()
  local c = ns.char
  if not c then return end
  local tally = NewTally()
  local any = false
  for slot = 1, 19 do
    local okId, id = pcall(GetInventoryItemID, "player", slot)
    id = okId and ns.num(id) or nil
    if id then
      any = true
      local okL, link = pcall(GetInventoryItemLink, "player", slot)
      link = okL and ns.str(link) or nil
      ns.NoteItem(id, link)
      TallyAdd(tally, id, 1, link)
    end
  end
  if any then c.equipped = { t = ns.now(), items = TallySorted(tally) } end
end

local function SnapshotMoney()
  local c = ns.char
  if c and ns.moneyReady then
    c.money = GetMoney()
    c.money_t = ns.now()
  end
end

function ns.SnapshotAll()
  SnapshotBags()
  SnapshotBank()
  SnapshotEquipped()
  SnapshotMoney()
end

-- One timer at a time: a burst of bag events becomes a single snapshot half a second later.
local function QueueSnapshot()
  ns.Debounce("snapshot", 0.5, ns.SnapshotAll)
end

ns.On("BAG_UPDATE_DELAYED", QueueSnapshot)
ns.On("PLAYER_EQUIPMENT_CHANGED", QueueSnapshot)
ns.On("PLAYERBANKSLOTS_CHANGED", QueueSnapshot)
ns.On("PLAYERBANKBAGSLOTS_CHANGED", QueueSnapshot)
ns.On("PLAYERREAGENTBANKSLOTS_CHANGED", QueueSnapshot)
ns.openHandlers.bank = QueueSnapshot
-- The bank is read one last time while it is still readable.
ns.closeHandlers.bank = SnapshotBank

---------------------------------------------------------------------------------------------------
-- Mail
---------------------------------------------------------------------------------------------------

ns.inbox = {}   -- index -> entry, from the last MAIL_INBOX_UPDATE

local ATTACH_MAX = ATTACHMENTS_MAX_RECEIVE or 16

-- Turns a game format string ("Auction expired: %s") into a Lua pattern, so return mails are
-- recognised by the game's own text in whatever language the client uses.
local function FormatPattern(fmt)
  if type(fmt) ~= "string" then return nil end
  local PH = "\1"
  local s = fmt:gsub("%%%d%$s", PH)
  s = s:gsub("%%s", PH)
  s = s:gsub("[%^%$%(%)%%%.%[%]%*%+%-%?]", "%%%0")
  s = s:gsub(PH, "(.+)")
  return "^" .. s .. "$"
end

local returnPatterns   -- built on first use
local function ReturnPatterns()
  if not returnPatterns then
    returnPatterns = {
      { why = "expired", pattern = FormatPattern(AUCTION_EXPIRED_MAIL_SUBJECT) },
      { why = "cancelled", pattern = FormatPattern(AUCTION_REMOVED_MAIL_SUBJECT) },
      { why = "outbid", pattern = FormatPattern(AUCTION_OUTBID_MAIL_SUBJECT) },
    }
  end
  return returnPatterns
end

-- Reads one inbox mail into a plain table (header, money, attachments).
local function ReadMail(index)
  if not GetInboxHeaderInfo then return nil end
  local ok, _, _, sender, subject, money, cod, daysLeft = pcall(GetInboxHeaderInfo, index)
  if not ok then return nil end
  local entry = {
    from = ns.str(sender),
    subject = ns.str(subject),
    money = ns.num(money) or 0,
    cod = ns.num(cod) or 0,
    days = ns.num(daysLeft),
    items = {},
  }
  for slot = 1, ATTACH_MAX do
    local v = { pcall(GetInboxItem, index, slot) }
    if v[1] and ns.str(v[2]) then
      -- Modern clients return name, itemID, texture, count, quality, canUse; older ones have no itemID.
      local count
      if v[7] ~= nil then count = ns.num(v[5]) else count = ns.num(v[4]) end
      local okL, link = pcall(GetInboxItemLink, index, slot)
      link = okL and ns.str(link) or nil
      local id = ns.LinkItemID(link)
      if not id and v[7] ~= nil then id = ns.num(v[3]) end
      if id then
        entry.items[#entry.items + 1] = { slot = slot, id = id, count = count or 1, link = link, name = v[2] }
      end
    end
  end
  return entry
end

ns.ReadMail = ReadMail

-- true the first time a mail with this signature and expiry time is seen. Mails are matched by what
-- they say plus their expiry time (now + days left), which is stable while the mail exists.
-- nth: how many identical mails came before this one in the same inbox scan (two identical stacks
-- that sold together are two mails), so the nth copy is new only if fewer than n+1 were seen.
local function FirstTime(base, expiry, nth)
  local seen = ns.db.mail_seen
  local list = seen[base]
  if not list then
    list = {}
    seen[base] = list
  end
  local matches = 0
  for _, e in ipairs(list) do
    if math.abs((e.e or 0) - expiry) <= 300 then matches = matches + 1 end
  end
  if matches > (nth or 0) then return false end
  list[#list + 1] = { e = expiry, t = ns.now() }
  return true
end

-- Counts identical mails within one inbox scan (occ is that scan's table; nil outside a scan).
local function Nth(occ, base, expiry)
  if not occ then return 0 end
  local list = occ[base] or {}
  occ[base] = list
  local n = 0
  for _, e in ipairs(list) do
    if math.abs(e - expiry) <= 300 then n = n + 1 end
  end
  list[#list + 1] = expiry
  return n
end

-- Invoices recorded this session, by signature, so a buyer name that loads late can be filled in.
local invoiceEvents = {}

-- Records an AH invoice or AH return mail the first time it is seen.
local function ProcessMail(index, entry, occ)
  if not entry or not entry.subject then return end
  if RETRIEVING_DATA and entry.subject == RETRIEVING_DATA then return end
  local now = ns.now()
  local expiry = entry.days and math.floor(now + entry.days * 86400) or 0
  local sent = entry.days and (expiry - MAIL_LIFE) or nil   -- estimated from the days left

  -- GetInboxInvoiceInfo: invoiceType, itemName, playerName, bid, buyout, deposit, consignment (the
  -- AH cut), moneyDelay, etaHour, etaMin, count, commodity
  if GetInboxInvoiceInfo then
    local ok, itype, item, other, bid, buyout, deposit, cut, delay, _, _, count = pcall(GetInboxInvoiceInfo, index)
    if ok and ns.str(itype) then
      -- The buyer's name is not part of the signature: it can load a moment after the rest of the
      -- invoice, and the same mail must not be recorded twice. A late name is filled in instead.
      local base = table.concat({
        "inv", tostring(itype), tostring(item), tostring(bid), tostring(buyout),
        tostring(deposit), tostring(cut), tostring(count),
      }, "|")
      if FirstTime(base, expiry, Nth(occ, base, expiry)) then
        local ev = ns.Add("invoice", {
          type = itype, item = ns.str(item), other = ns.str(other),
          bid = ns.num(bid), buyout = ns.num(buyout), deposit = ns.num(deposit), cut = ns.num(cut),
          delay = ns.num(delay), count = ns.num(count), sent = sent,
          v = 2,   -- 2: buyer name not in the signature, so a mail is never recorded twice
        })
        if ev then
          local list = invoiceEvents[base] or {}
          invoiceEvents[base] = list
          list[#list + 1] = { e = expiry, ev = ev }
        end
      elseif ns.str(other) then
        for _, r in ipairs(invoiceEvents[base] or {}) do
          if not r.ev.other and math.abs(r.e - expiry) <= 300 then
            r.ev.other = ns.str(other)
            break
          end
        end
      end
      return
    end
  end

  -- AH mails that give items or money back: expired, cancelled, outbid.
  for _, p in ipairs(ReturnPatterns()) do
    local name = p.pattern and entry.subject:match(p.pattern)
    if name then
      local item, count = name, nil
      local stripped, n = name:match("^(.*) %((%d+)%)$")
      if stripped then item, count = stripped, tonumber(n) end
      local first = entry.items[1]
      count = count or (first and first.count) or nil
      local id = first and first.id or nil
      local base = table.concat({
        "ret", p.why, tostring(item), tostring(id), tostring(count), tostring(entry.money),
      }, "|")
      if FirstTime(base, expiry, Nth(occ, base, expiry)) then
        ns.Add("ah_return", {
          why = p.why, item = item, id = id, count = count, money = entry.money, sent = sent,
        })
      end
      return
    end
  end
end
ns.ProcessMail = ProcessMail

function ns.ScanMail()
  local c = ns.char
  if not (c and GetInboxNumItems) then return end
  local okN, shown = pcall(GetInboxNumItems)
  shown = okN and ns.num(shown) or 0
  local cache = {}
  local tally = NewTally()
  local money = 0
  local occ = {}
  for index = 1, shown do
    local entry = ReadMail(index)
    if entry then
      cache[index] = entry
      money = money + entry.money
      for _, it in ipairs(entry.items) do
        ns.NoteItem(it.id, it.link)
        TallyAdd(tally, it.id, it.count, it.link)
      end
      ProcessMail(index, entry, occ)
    end
  end
  ns.inbox = cache
  c.mail = { t = ns.now(), money = money, items = TallySorted(tally) }
end

ns.On("MAIL_INBOX_UPDATE", function() ns.ScanMail() end)
ns.openHandlers.mail = function() ns.ScanMail() end
-- When a mail closes after its contents were taken, the invoice may only be readable from the cache.
ns.On("CLOSE_INBOX_ITEM", function(_, index)
  index = ns.num(index)
  if index then ProcessMail(index, ns.inbox[index]) end
end)

---------------------------------------------------------------------------------------------------
-- Professions and skills
---------------------------------------------------------------------------------------------------

-- Skill-line ids of the Classic-era professions (names are language dependent, ids are not).
local PROFESSION_LINES = {
  [171] = true,  -- Alchemy
  [164] = true,  -- Blacksmithing
  [333] = true,  -- Enchanting
  [202] = true,  -- Engineering
  [182] = true,  -- Herbalism
  [165] = true,  -- Leatherworking
  [186] = true,  -- Mining
  [393] = true,  -- Skinning
  [197] = true,  -- Tailoring
  [185] = true,  -- Cooking
  [129] = true,  -- First Aid
  [356] = true,  -- Fishing
  [755] = true,  -- Jewelcrafting
  [773] = true,  -- Inscription
}
ns.GATHER_LINES = { [186] = true, [182] = true, [393] = true, [356] = true }

local professionLineSet   -- PROFESSION_LINES plus whatever the game lists, built on first use
local function ProfessionLines()
  if professionLineSet then return professionLineSet end
  professionLineSet = {}
  for id in pairs(PROFESSION_LINES) do professionLineSet[id] = true end
  local api = C_TradeSkillUI
  if api and api.GetAllProfessionTradeSkillLines then
    local ok, ids = pcall(api.GetAllProfessionTradeSkillLines)
    if ok and type(ids) == "table" then
      for _, id in ipairs(ids) do
        id = ns.num(id)
        if id then professionLineSet[id] = true end
      end
    end
  end
  return professionLineSet
end

-- Adds one reading to `found` (keyed by name). Where sources disagree the higher number wins,
-- because a skill only goes up and a stale source must not hold it down.
local function Collect(found, name, rank, maxRank, modifier, line)
  name, rank = ns.str(name), ns.num(rank)
  if not name or not rank then return end
  maxRank = ns.num(maxRank) or 0
  modifier = ns.num(modifier) or 0
  line = ns.num(line)
  local p = found[name]
  if not p then
    found[name] = { name = name, skill = rank, max = maxRank, modifier = modifier, line = line }
  else
    if rank > p.skill then p.skill = rank end
    if maxRank > p.max then p.max = maxRank end
    if modifier > p.modifier then p.modifier = modifier end
    p.line = p.line or line
  end
end

-- The profession window that is open right now: name, skill line id, rank, cap, modifier.
-- Forever: GetChildProfessionInfo hands back an empty table (professionID 0) when there is no child
-- line, and the base info is the one to read then (the same way RXPProfessions reads it).
local function ForeignWindow()
  local api = C_TradeSkillUI
  if not api then return false end
  return Says(api.IsTradeSkillLinked) or Says(api.IsTradeSkillGuild) or Says(api.IsNPCCrafting)
      or Says(IsTradeSkillLinked)
end

local function OpenProfession()
  local api = C_TradeSkillUI
  if not api or ForeignWindow() then return nil end
  local info
  if api.GetChildProfessionInfo then
    local ok, i = pcall(api.GetChildProfessionInfo)
    if ok and type(i) == "table" and (ns.num(i.professionID) or 0) ~= 0 then info = i end
  end
  if not info and api.GetBaseProfessionInfo then
    local ok, i = pcall(api.GetBaseProfessionInfo)
    if ok and type(i) == "table" then info = i end
  end
  if not info then return nil end
  local name = ns.str(info.parentProfessionName) or ns.str(info.professionName)
  if not name then return nil end
  local line = ns.num(info.parentProfessionID) or ns.num(info.professionID)
  return name, line, ns.num(info.skillLevel), ns.num(info.maxSkillLevel), ns.num(info.skillModifier)
end

-- Reads every profession from the skill APIs this client has. C_SkillInfo is Forever's (a table per
-- line); GetProfessions is the retail-style list; the open profession window adds its own reading.
-- Headers are NOT expanded or collapsed (that would change the player's UI), so the lists are
-- merged: a profession under a folded header is still found through GetProfessions.
local function ReadProfessions()
  local found = {}
  local lines = ProfessionLines()

  local si = C_SkillInfo
  if si and si.GetNumSkillLines and si.GetSkillLineInfo then
    local okN, n = pcall(si.GetNumSkillLines)
    n = okN and ns.num(n) or 0
    for i = 1, n do
      local ok, info = pcall(si.GetSkillLineInfo, i)
      if ok and type(info) == "table" and not info.isHeader then
        local id = ns.num(info.skillID)
        if id and lines[id] then
          Collect(found, info.name, info.rank, info.maxRank, info.skillModifier or info.modifier, id)
        end
      end
    end
  end

  if GetProfessions and GetProfessionInfo then
    local ok, a, b, c, d, e = pcall(GetProfessions)
    if ok then
      local indexes = { a, b, c, d, e }   -- may have holes (no second profession), so no ipairs
      for slot = 1, 5 do
        local index = indexes[slot]
        if index then
          -- name, icon, rank, maxRank, numSpells, spellOffset, skillLine, rankModifier
          local r = { pcall(GetProfessionInfo, index) }
          if r[1] then Collect(found, r[2], r[4], r[5], r[9], r[8]) end
        end
      end
    end
  end

  -- Classic-style skill list, only when nothing else answered and the game can name the professions.
  if not next(found) and GetNumSkillLines and GetSkillLineInfo
      and C_TradeSkillUI and C_TradeSkillUI.GetTradeSkillDisplayName then
    local names = {}
    for id in pairs(PROFESSION_LINES) do
      local ok, name = pcall(C_TradeSkillUI.GetTradeSkillDisplayName, id)
      if ok and ns.str(name) then names[name] = id end
    end
    local okN, n = pcall(GetNumSkillLines)
    n = okN and ns.num(n) or 0
    for i = 1, n do
      local r = { pcall(GetSkillLineInfo, i) }
      -- name, isHeader, isExpanded, rank, tempPoints, modifier, maxRank
      if r[1] and not r[3] and names[r[2]] then
        Collect(found, r[2], r[5], r[8], r[7], names[r[2]])
      end
    end
  end

  local name, line, skill, cap, modifier = OpenProfession()
  if name and skill then Collect(found, name, skill, cap, modifier, line) end
  return found
end

-- Called after each skill reading change; tags a skill event with what probably caused it.
local recentSkillEvents = {}   -- { ev =, gt = }

local function TagSkill(ev)
  local gt = GetTime()
  local spell = ns.lastSpell
  local spellRecent = spell and gt - spell.gt <= 3
  if spellRecent then ev.spell = spell.id end
  local after = "other"
  if ns.lastTrain and gt - ns.lastTrain <= 3 then
    after = "train"
  elseif spellRecent and ns.recipeBySpell[spell.id] then
    after = "craft"
  elseif ev.line and ns.GATHER_LINES[ev.line] then
    local loot = ns.lastLoot
    if spellRecent or (loot and gt - loot.gt <= 3) then after = "gather" end
  end
  ev.after = after
end
ns.TagSkill = TagSkill

-- A craft / gather spell or a loot window that arrives just after a skill change still tags it.
function ns.RetagSkills()
  local gt = GetTime()
  local i = 1
  while i <= #recentSkillEvents do
    local r = recentSkillEvents[i]
    if gt - r.gt > 3 then
      table.remove(recentSkillEvents, i)
    else
      TagSkill(r.ev)
      i = i + 1
    end
  end
end

function ns.ScanProfessions()
  local c = ns.char
  if not c then return end
  local found = ReadProfessions()
  if not next(found) then return end   -- the skill lists are not loaded yet: keep what we have

  local previous = {}
  if type(c.professions) == "table" then
    for _, p in ipairs(c.professions) do previous[p.name] = p end
  end

  local now = ns.now()
  local list = {}
  for name, p in pairs(found) do
    p.t = now
    list[#list + 1] = p
    local old = previous[name]
    if old and (old.skill ~= p.skill or old.max ~= p.max) then
      local ev = ns.Add("skill", {
        profession = name, from = old.skill, to = p.skill, max_from = old.max, max_to = p.max,
        line = p.line,
      })
      if ev then
        TagSkill(ev)
        recentSkillEvents[#recentSkillEvents + 1] = { ev = ev, gt = GetTime() }
      end
    end
  end
  table.sort(list, function(a, b) return a.name < b.name end)
  c.professions = list
end

local function QueueProfessions()
  ns.Debounce("professions", 0.3, ns.ScanProfessions)
end
ns.On("SKILL_LINES_CHANGED", QueueProfessions)
ns.On("CHAT_MSG_SKILL", QueueProfessions)
ns.On("NEW_RECIPE_LEARNED", QueueProfessions)

---------------------------------------------------------------------------------------------------
-- Recipes (read while a profession window is open)
---------------------------------------------------------------------------------------------------

ns.recipeBySpell = {}   -- spell id -> { prof = profession name, rec = recipe table }

local DIFFICULTY = { [0] = "optimal", [1] = "medium", [2] = "easy", [3] = "trivial" }
local lastRecipeScan = {}   -- profession name -> GetTime()

function ns.RebuildRecipeIndex()
  local index = {}
  local c = ns.char
  if c and type(c.recipes) == "table" then
    for prof, book in pairs(c.recipes) do
      if type(book) == "table" and type(book.list) == "table" then
        for _, rec in ipairs(book.list) do
          if rec.spell and rec.learned then index[rec.spell] = { prof = prof, rec = rec } end
        end
      end
    end
  end
  ns.recipeBySpell = index
end

-- Output item, yield and required reagents of a recipe (the first reagent of each required slot).
local function ReadSchematic(api, id, rec)
  local s = api.GetRecipeSchematic(id, false)
  if type(s) ~= "table" then return end
  local out = ns.num(s.outputItemID)
  if out and out > 0 then rec.output = out end
  rec.min = ns.num(s.quantityMin)
  rec.max = ns.num(s.quantityMax)
  local reagents = {}
  local slots = s.reagentSlotSchematics
  if type(slots) == "table" then
    for _, slot in ipairs(slots) do
      local reagent = type(slot.reagents) == "table" and slot.reagents[1] or nil
      local rid = reagent and ns.num(reagent.itemID)
      local qty = ns.num(slot.quantityRequired)
      if rid and qty and qty > 0 and slot.required ~= false then
        reagents[#reagents + 1] = { id = rid, count = qty }
      end
    end
  end
  rec.reagents = reagents
end

function ns.ScanRecipes(force)
  local c = ns.char
  local api = C_TradeSkillUI
  if not (c and api and api.GetAllRecipeIDs and api.GetRecipeInfo) then return end
  if api.IsTradeSkillReady and not Says(api.IsTradeSkillReady) then return end   -- list still loading
  if Says(api.IsDataSourceChanging) then return end
  local prof, _, skill, cap = OpenProfession()
  if not prof then return end

  local gt = GetTime()
  if not force and lastRecipeScan[prof] and gt - lastRecipeScan[prof] < 10 then return end

  local ok, ids = pcall(api.GetAllRecipeIDs)
  if not ok or type(ids) ~= "table" or #ids == 0 then return end

  -- Schematics do not change, so recipes seen before keep their reagents.
  local old = {}
  if type(c.recipes) == "table" and type(c.recipes[prof]) == "table" and type(c.recipes[prof].list) == "table" then
    for _, r in ipairs(c.recipes[prof].list) do old[r.spell] = r end
  end

  -- At the rank's cap the game says no recipe can skill up; that is about the cap, not the recipe,
  -- so colours are kept as the game gave them then (the RXPProfessions finding on Forever).
  local capped = skill and cap and cap > 0 and skill >= cap
  local list, anyLearned = {}, false
  for _, rawId in ipairs(ids) do
    local id = ns.num(rawId)
    if id then
      local okR, r = pcall(api.GetRecipeInfo, id)
      if okR and type(r) == "table" and ns.str(r.name) then
        local learned = r.learned and true or false
        if learned then anyLearned = true end
        local diff = DIFFICULTY[ns.num(r.relativeDifficulty)] or "unknown"
        if learned and r.canSkillUp == false and not capped then diff = "trivial" end
        local rec = { spell = id, name = r.name, learned = learned, difficulty = diff }
        local prev = old[id]
        if prev and prev.reagents then
          rec.output, rec.min, rec.max, rec.reagents = prev.output, prev.min, prev.max, prev.reagents
        elseif api.GetRecipeSchematic then
          local okS, err = pcall(ReadSchematic, api, id, rec)
          if not okS then ns.LogError("ReadSchematic", err) end
        end
        list[#list + 1] = rec
      end
    end
  end
  -- The list can arrive empty on the first event of an opening window: nothing learned yet is not
  -- the same as nothing known, so wait for the next event rather than wipe what was saved.
  if not anyLearned then return end

  lastRecipeScan[prof] = gt
  if type(c.recipes) ~= "table" then c.recipes = {} end
  c.recipes[prof] = { t = ns.now(), list = list }
  ns.RebuildRecipeIndex()
  QueueProfessions()
end

local function QueueRecipes()
  ns.Debounce("recipes", 0.5, ns.ScanRecipes)
end
ns.On("TRADE_SKILL_SHOW", function()
  lastRecipeScan = {}   -- a freshly opened window is always read
  QueueRecipes()
end)
ns.On("TRADE_SKILL_LIST_UPDATE", QueueRecipes)
ns.On("TRADE_SKILL_DATA_SOURCE_CHANGED", QueueRecipes)
ns.On("CRAFT_SHOW", QueueRecipes)     -- older enchanting window, if this client still has it
ns.On("CRAFT_UPDATE", QueueRecipes)
ns.On("TRADE_SKILL_UPDATE", QueueRecipes)

---------------------------------------------------------------------------------------------------
-- Trainer
---------------------------------------------------------------------------------------------------

local STATUS = { available = true, unavailable = true, used = true }

-- One trainer service: { name, status, cost, group, skill, level }.
-- GetTrainerServiceInfo returns (name, type, ...) on Forever and (name, subText, type) on Classic;
-- whichever of the 2nd/3rd values is a known status is used.
function ns.TrainerService(index)
  if not GetTrainerServiceInfo then return nil end
  local ok, name, second, third = pcall(GetTrainerServiceInfo, index)
  name = ok and ns.str(name) or nil
  if not name then return nil end
  local status = STATUS[second] and second or (STATUS[third] and third or nil)
  if not status then return nil end   -- headers and anything else
  local s = { name = name, status = status }
  if GetTrainerServiceCost then
    local okC, cost = pcall(GetTrainerServiceCost, index)
    s.cost = okC and ns.num(cost) or 0
  end
  if GetTrainerServiceLevelReq then
    local okL, level = pcall(GetTrainerServiceLevelReq, index)
    s.level = okL and ns.num(level) or 0
  end
  local reqName
  if GetTrainerServiceSkillReq then
    local okR, skillName, rank = pcall(GetTrainerServiceSkillReq, index)
    if okR then
      reqName = ns.str(skillName)
      s.skill = ns.num(rank) or 0
    end
  end
  -- Which profession the service belongs to: the game's skill line text, else the required skill.
  local group
  if GetTrainerServiceSkillLine then
    local okG, line = pcall(GetTrainerServiceSkillLine, index)
    group = okG and ns.str(line) or nil
  end
  s.group = group or reqName or "General"
  return s
end

local function SpellOfService(index)
  if not (C_TooltipInfo and C_TooltipInfo.GetTrainerService) then return nil end
  local ok, data = pcall(C_TooltipInfo.GetTrainerService, index)
  if ok and type(data) == "table" then return ns.num(data.id) end
  return nil
end

local MAX_TRAINER_ENTRIES = 300

function ns.ScanTrainer()
  local c = ns.char
  if not (c and GetNumTrainerServices) then return end
  local okN, n = pcall(GetNumTrainerServices)
  n = okN and ns.num(n) or 0
  if n <= 0 then return end
  local groups = {}
  for i = 1, math.min(n, MAX_TRAINER_ENTRIES) do
    local s = ns.TrainerService(i)
    if s then
      local g = groups[s.group]
      if not g then
        g = {}
        groups[s.group] = g
      end
      g[#g + 1] = {
        name = s.name, status = s.status, skill = s.skill or 0, cost = s.cost or 0,
        level = s.level or 0, spell = SpellOfService(i),
      }
    end
  end
  if type(c.trainer) ~= "table" then c.trainer = {} end
  local now = ns.now()
  for group, list in pairs(groups) do
    c.trainer[group] = { t = now, list = list }
  end
end

ns.openHandlers.trainer = function() ns.Debounce("trainer", 0.3, ns.ScanTrainer) end
ns.On("TRAINER_UPDATE", function()
  if ns.IsOpen("trainer") then ns.Debounce("trainer", 0.3, ns.ScanTrainer) end
end)

---------------------------------------------------------------------------------------------------
-- Merchants
---------------------------------------------------------------------------------------------------

ns.npc = nil   -- NPC id of the merchant / trainer that is open

-- name, price (per stack), stack size, numAvailable (-1 = unlimited), hasExtendedCost
function ns.MerchantItem(index)
  if C_MerchantFrame and C_MerchantFrame.GetItemInfo then
    local ok, info = pcall(C_MerchantFrame.GetItemInfo, index)
    if ok and type(info) == "table" then
      return ns.str(info.name), ns.num(info.price), ns.num(info.stackCount), ns.num(info.numAvailable),
          info.hasExtendedCost and true or false
    end
  end
  if GetMerchantItemInfo then
    local ok, name, _, price, stack, avail, _, _, extended = pcall(GetMerchantItemInfo, index)
    if ok then return ns.str(name), ns.num(price), ns.num(stack), ns.num(avail), extended and true or false end
  end
  return nil
end

function ns.ScanMerchant()
  if not (ns.char and ns.IsOpen("merchant") and GetMerchantNumItems) then return end
  local guid = UnitGUID("npc")
  local npc = ns.GuidID(guid)
  if npc then ns.npc = npc end
  if not npc then return end
  local okN, n = pcall(GetMerchantNumItems)
  n = okN and ns.num(n) or 0
  local items = {}
  for i = 1, n do
    local name, price, stack, avail, extended = ns.MerchantItem(i)
    local okL, link = pcall(GetMerchantItemLink, i)
    link = okL and ns.str(link) or nil
    local id = ns.LinkItemID(link)
    if id then
      ns.NoteItem(id, link)
      local cost_items = extended
      if not cost_items and GetMerchantItemCostInfo then
        local okI, count = pcall(GetMerchantItemCostInfo, i)
        cost_items = okI and (ns.num(count) or 0) > 0
      end
      items[#items + 1] = {
        id = id, price = price or 0, stack = stack or 1, limited = avail or -1, cost_items = cost_items and true or false,
      }
    end
  end
  if #items == 0 then return end   -- inventory not loaded yet; MERCHANT_UPDATE will bring it
  local map, x, y = ns.Position()
  local okName, name = pcall(UnitName, "npc")
  ns.db.merchants[npc] = {
    name = okName and ns.str(name) or nil, map = map, x = x, y = y, t = ns.now(), items = items,
  }
end

ns.openHandlers.merchant = ns.ScanMerchant
ns.closeHandlers.merchant = function() ns.npc = nil end
ns.On("MERCHANT_UPDATE", function()
  if ns.IsOpen("merchant") then ns.Debounce("merchant", 0.3, ns.ScanMerchant) end
end)

---------------------------------------------------------------------------------------------------
-- Owned auctions (what the Blizzard UI's Auctions tab already fetched; never queried here)
---------------------------------------------------------------------------------------------------

ns.owned = {}   -- auctionID -> entry, from the last OWNED_AUCTIONS_UPDATED

function ns.ScanOwnedAuctions()
  local c = ns.char
  local api = C_AuctionHouse
  if not (c and api and api.GetNumOwnedAuctions and api.GetOwnedAuctionInfo) then return end
  local okN, n = pcall(api.GetNumOwnedAuctions)
  n = okN and ns.num(n) or 0
  local list, index = {}, {}
  for i = 1, n do
    local ok, a = pcall(api.GetOwnedAuctionInfo, i)
    if ok and type(a) == "table" then
      local link = ns.str(a.itemLink)
      local id = (type(a.itemKey) == "table" and ns.num(a.itemKey.itemID)) or ns.LinkItemID(link)
      if id then
        ns.NoteItem(id, link)
        local entry = {
          auction = ns.num(a.auctionID), id = id, count = ns.num(a.quantity) or 1,
          buyout = ns.num(a.buyoutAmount) or 0, bid = ns.num(a.bidAmount) or 0,
          status = ns.num(a.status) or 0, time_left = ns.num(a.timeLeft), link = link,
          bidder = (ns.str(a.bidder) ~= nil),
        }
        list[#list + 1] = entry
        if entry.auction then index[entry.auction] = entry end
      end
    end
  end
  ns.owned = index
  c.owned_auctions = { t = ns.now(), list = list }
end

ns.On("OWNED_AUCTIONS_UPDATED", function()
  ns.ScanOwnedAuctions()
  ns.Add("owned", {})
end)

---------------------------------------------------------------------------------------------------
-- Hooks into the start-up sequence (called from Core.lua)
---------------------------------------------------------------------------------------------------

function ns.OnLogin()
  ns.RebuildRecipeIndex()
end

function ns.OnEnterWorld()
  QueueSnapshot()
  QueueProfessions()
end

function ns.OnLogout()
  -- Nothing is re-read here: at PLAYER_LOGOUT the client can already report 0 gold and empty bags.
  -- Money, bags, bank and gear are kept current by their own events, so what is saved is the last
  -- good read. Professions are safe: an empty read keeps what we have.
  ns.Safe("logout professions", ns.ScanProfessions)
end
