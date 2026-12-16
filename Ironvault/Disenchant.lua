--[[
Ironvault - Disenchant.lua

Two jobs (docs/auction-ui-contracts.md section 10):

1. VALUE. The expected value of disenchanting a green, blue or purple weapon or armour piece, and what one
   disenchant gives, for the tooltip's "Disenchant ..." lines and "Best:" advice (Tooltip.lua) and the
   Disenchant window (DisenchantPanel.lua).

   The outcome table comes from the desktop (ironvault/data/disenchant.toml, written into Prices.lua as
   ns.prices.d). The table is an ASSUMPTION (DisenchanterPlus 3.0.4.1's bands and percentages, by the
   project's decision, until your own disenchants say otherwise). Since 2.1.0 the desktop also writes what your own
   recorded disenchants gave per band (d.obs), the band rule (d.rule) and d.min_obs:
     * The band is the first one whose quality matches, whose kind is the item's ("armor"/"weapon") or "any",
       and whose range holds the item's level: its REQUIRED level when d.rule == "req", else its base item
       level (C_Item.GetItemInfo's itemLevel; also when d.rule is missing, which means undecided).
     * d.obs["<q>:<kind>:<lo>"] (the matched band's own quality, kind and lo) = { n =, bad =, out = { [id] =
       { hits =, units = } } }. From n >= d.min_obs (30 when missing) your own figures replace the table's:
       chance = hits / n, average units = units / hits. Below that the table's figures are used and the
       label says how many of yours there are. bad = results the table says the band can't give.
     * Each outcome adds chance x average quantity x the unit price of what it gives. The unit price is the
       cheapest ask now (this session's full scan, else Prices.lua), else the 7-day median low. These are
       asks, not sales. The total is reduced by the AH cut (Prices.lua's cut), as the desktop does.
     * An outcome with no price at all makes the whole value nil (no figure is shown).
   A Prices.lua without rule/obs/min_obs (older file) gives the table's figures, labelled "assumed".

2. RECORD. One `disenchant` event (contract 10.1) for every Disenchant cast (spell 13262) whose input item
   is known for certain, written when that cast's loot window is read (Gather.lua hands the loot over; its
   own `loot` event is unchanged):
     * via "button": the Disenchant window's button. Its PreClick captures the chosen bag item
       (ns.DisenchantArm); the cast sent within a second after it must be for that slot, still holding that
       item, and (when the game names the target) that item's name.
     * via "manual": a cast made another way (spell book, macro). The input is taken only when it can be
       identified uniquely: the cast's target name matches exactly one disenchantable bag item (or exactly
       one of them is locked by the cast), or exactly one disenchantable item disappeared from the bags
       when the cast succeeded. Otherwise nothing is written.
     * The loot must belong to the cast (same castGUID's success, loot within 3 seconds of it, or opened
       during the cast just before the success) and must consist of enchanting materials only (the ids in
       Prices.lua d.names, else the built-in list below). A window with anything else in it (a clam opened
       right after a disenchant, a corpse, money) is not this cast's loot.

SAFETY: reads ns.prices, ns.sessionScan (via Tooltip.lua's accessors), the client's cached item info, bag
slots and the cast events. Nothing is requested, queried, cast or sent; recording only writes IronvaultDB.
The cast itself is made by the player: by hand, or by a click on DisenchantPanel.lua's secure button.
]]

local _, ns = ...
ns.loaded["Disenchant.lua"] = true

local floor, tonumber, type, ipairs, pairs = math.floor, tonumber, type, ipairs, pairs

local DISENCHANT = 13262
ns.DISENCHANT_SPELL = DISENCHANT

local WEAPON_CLASS, ARMOR_CLASS = 2, 4
local DEFAULT_MIN_OBS = 30
-- The table's quality (a number, or a name as in disenchant.toml) -> the game's item quality.
local QUALITY = { [2] = 2, [3] = 3, [4] = 4, uncommon = 2, green = 2, rare = 3, blue = 3, epic = 4, purple = 4 }

---------------------------------------------------------------------------------------------------
-- Item facts
---------------------------------------------------------------------------------------------------

-- What C_Item.GetItemInfo says about an item, or nil when the client hasn't cached it:
-- { id, name, q, ilvl (base item level), req (required level), class, sub, icon }
function ns.DisenchantItemFacts(idOrLink)
  local id = tonumber(idOrLink) or ns.LinkItemID(idOrLink)
  if not id then return nil end
  local fn = (C_Item and C_Item.GetItemInfo) or GetItemInfo
  if not fn then return nil end
  local ok, name, _, quality, ilvl, req, _, _, _, _, icon, _, classID, subclassID = pcall(fn, id)
  if not ok or not ns.str(name) then return nil end
  return {
    id = id, name = name, q = ns.num(quality), ilvl = ns.num(ilvl), req = ns.num(req) or 0,
    class = ns.num(classID), sub = ns.num(subclassID), icon = ns.plain(icon),
  }
end

local function KindOf(classID)
  if classID == WEAPON_CLASS then return "weapon" end
  if classID == ARMOR_CLASS then return "armor" end
  return nil
end

local function MaterialName(d, id)
  local names = type(d) == "table" and type(d.names) == "table" and d.names or nil
  local name = names and ns.str(names[id])
  if not name and C_Item and C_Item.GetItemNameByID then
    local ok, n = pcall(C_Item.GetItemNameByID, id)
    if ok then name = ns.str(n) end
  end
  return name or ("item " .. id)
end
ns.DisenchantMaterialName = function(id)
  local P = ns.prices
  return MaterialName(type(P) == "table" and P.d or nil, id)
end

---------------------------------------------------------------------------------------------------
-- 1. Value
---------------------------------------------------------------------------------------------------

-- The band for this quality, kind and level, or nil.
local function FindBand(d, quality, kind, level)
  local bands = d.bands
  if type(bands) ~= "table" then return nil end
  for _, b in ipairs(bands) do
    if type(b) == "table" then
      local bq = QUALITY[b.q] or QUALITY[b.quality]
      local lo, hi = tonumber(b.lo or b.ilvl_min), tonumber(b.hi or b.ilvl_max)
      if bq == quality and (b.kind == kind or b.kind == "any") and lo and hi and lo <= level and level <= hi then
        return b, bq, lo
      end
    end
  end
  return nil
end

-- Copper per unit of a dust, essence or shard: the cheapest ask now, else the 7-day median low.
local function UnitPrice(id)
  local m = ns.CurrentLowest and ns.CurrentLowest(id)
  if m then return m end
  return ns.Median7 and ns.Median7(id) or nil
end

-- The figures in force for an item, or nil (no prices, not cached, not disenchantable, no band):
--   { outcomes = { {item=, name=, chance= (%), min=, max=, avg=}, ... } most likely first,
--     observed = true when your own disenchants replace the table, n =, bad =, label =, key = }
-- With observed figures min and max are nil and avg is the average units per hit.
local function Figures(idOrLink)
  local P = ns.Prices and ns.Prices()
  local d = P and P.d
  if type(d) ~= "table" then return nil end
  local facts = ns.DisenchantItemFacts(idOrLink)
  if not facts or not facts.q or facts.q < 2 or facts.q > 4 then return nil end
  local kind = KindOf(facts.class)
  if not kind then return nil end
  local level = (d.rule == "req") and facts.req or facts.ilvl
  if not level then return nil end
  local band, bq, lo = FindBand(d, facts.q, kind, floor(level))
  local out = band and (band.out or band.outcomes)
  if type(out) ~= "table" or #out == 0 then return nil end

  local key = bq .. ":" .. tostring(band.kind) .. ":" .. lo
  local obs = type(d.obs) == "table" and d.obs[key] or nil
  if type(obs) ~= "table" then obs = nil end
  local n = obs and tonumber(obs.n) or 0
  local bad = obs and tonumber(obs.bad) or 0
  local minObs = tonumber(d.min_obs) or DEFAULT_MIN_OBS
  local fig = { n = n, bad = bad, key = key, outcomes = {}, observed = false }

  if n >= minObs and n > 0 and type(obs.out) == "table" then
    for id, o in pairs(obs.out) do
      id = tonumber(id)
      local hits = type(o) == "table" and tonumber(o.hits) or nil
      local units = type(o) == "table" and tonumber(o.units) or nil
      if id and hits and hits > 0 and units then
        fig.outcomes[#fig.outcomes + 1] = { item = id, name = MaterialName(d, id), chance = hits / n * 100,
          avg = units / hits }
      end
    end
    if #fig.outcomes > 0 then fig.observed = true end
  end
  if not fig.observed then
    fig.outcomes = {}
    for _, o in ipairs(out) do
      local item = tonumber(type(o) == "table" and o.item)
      local chance = tonumber(type(o) == "table" and o.chance)
      if item and chance and chance > 0 then
        local qmin = tonumber(o.min) or 1
        local qmax = tonumber(o.max) or qmin
        fig.outcomes[#fig.outcomes + 1] = { item = item, name = MaterialName(d, item), chance = chance,
          min = qmin, max = qmax, avg = (qmin + qmax) / 2 }
      elseif not item or not chance then
        return nil   -- a malformed table: show nothing rather than a wrong figure
      end
    end
    if #fig.outcomes == 0 then return nil end
  end
  table.sort(fig.outcomes, function(a, b)
    if a.chance ~= b.chance then return a.chance > b.chance end
    return a.item < b.item
  end)

  if fig.observed then
    fig.label = string.format("Disenchant (from %d of yours)", n)
  elseif n > 0 then
    fig.label = string.format("Disenchant (assumed, %d of yours)", n)
  else
    fig.label = "Disenchant (assumed)"
  end
  return fig, P
end

-- The figures in force (see Figures above), or nil.
function ns.DisenchantFigures(idOrLink)
  return (Figures(idOrLink))
end

-- What one disenchant gives: a list of { item=, name=, chance=, min=, max=, avg= }, most likely first, or nil.
function ns.DisenchantOutcomes(idOrLink)
  local fig = Figures(idOrLink)
  return fig and fig.outcomes or nil
end

-- expected, low, high in copper after the AH cut, or nil. ASSUMED unless the band's figures are your own
-- (ns.DisenchantFigures(...).observed; its label says which).
--   expected  the average over many disenchants
--   low/high  the least and the most one disenchant gives (cheapest outcome at its minimum quantity, most
--             valuable at its maximum; with your own figures, which keep no minimum or maximum, each
--             outcome's average quantity)
function ns.DisenchantValue(idOrLink)
  local fig, P = Figures(idOrLink)
  if not fig then return nil end
  local keep = 1 - (tonumber(P.cut) or 0.05)
  local gross, low, high = 0, nil, nil
  for _, o in ipairs(fig.outcomes) do
    local price = UnitPrice(o.item)
    if not price then return nil end
    gross = gross + o.chance / 100 * o.avg * price
    local a, b = (o.min or o.avg) * price, (o.max or o.avg) * price
    if not low or a < low then low = a end
    if not high or b > high then high = b end
  end
  if not low then return nil end
  return floor(gross * keep), floor(low * keep), floor(high * keep)
end

---------------------------------------------------------------------------------------------------
-- Disenchantable items in the bags (shared with DisenchantPanel.lua)
---------------------------------------------------------------------------------------------------

local function BagIds()
  local ids = {}
  local first = BACKPACK_CONTAINER or 0
  local last = NUM_TOTAL_EQUIPPED_BAG_SLOTS or NUM_BAG_SLOTS or 4
  for bag = first, last do ids[#ids + 1] = bag end
  return ids
end

local function NumSlots(bag)
  local fn = C_Container and C_Container.GetContainerNumSlots
  if not fn then return 0 end
  local ok, n = pcall(fn, bag)
  return (ok and ns.num(n)) or 0
end

local function LinkName(link)
  return type(link) == "string" and ns.str(link:match("|h%[(.-)%]|h")) or nil
end

local function IsQuestItem(bag, slot)
  local fn = C_Container and C_Container.GetContainerItemQuestInfo
  if not fn then return false end
  local ok, q = pcall(fn, bag, slot)
  if not ok or type(q) ~= "table" then return false end
  return q.isQuestItem == true or (ns.num(q.questID) or 0) > 0
end

-- The disenchantable item in a bag slot, or nil: a green, blue or purple weapon or armour piece the client
-- has cached and that isn't a quest item. Soulbound items count (they can be disenchanted).
--   { bag, slot, key = "bag:slot", id, link, name, suffix, count, locked, facts }
function ns.DisenchantableAt(bag, slot)
  local info = ns.ContainerInfo and ns.ContainerInfo(bag, slot)
  local id = info and ns.num(info.itemID)
  if not id then return nil end
  local facts = ns.DisenchantItemFacts(id)
  if not facts or not facts.q or facts.q < 2 or facts.q > 4 then return nil end
  if not KindOf(facts.class) then return nil end
  if IsQuestItem(bag, slot) then return nil end
  local link = ns.str(info.hyperlink)
  return {
    bag = bag, slot = slot, key = bag .. ":" .. slot, id = id, link = link,
    name = LinkName(link) or ns.str(info.itemName) or facts.name,
    suffix = ns.LinkSuffix(link), count = ns.num(info.stackCount) or 1,
    locked = info.isLocked == true, facts = facts,
  }
end

-- Every disenchantable item in the bags, in bag order.
function ns.DisenchantableBagItems()
  local list = {}
  for _, bag in ipairs(BagIds()) do
    for slot = 1, NumSlots(bag) do
      local e = ns.DisenchantableAt(bag, slot)
      if e then list[#list + 1] = e end
    end
  end
  return list
end

---------------------------------------------------------------------------------------------------
-- 2. Recording your own disenchants
---------------------------------------------------------------------------------------------------

local ARM_WINDOW = 1     -- seconds from the button's PreClick to the cast being sent
local CAST_MAX = 10      -- seconds a sent cast may take to succeed (Disenchant takes 3)
local LOOT_AFTER = 3     -- seconds after the success in which its loot window may open
local LOOT_BEFORE = 1    -- seconds a loot window opened during the cast may precede the success
local BAG_AFTER = 5      -- seconds after the success in which a disappearing item may still settle the input

-- Enchanting materials when Prices.lua has no d.names (placeholder file): dusts, essences, shards and the
-- Nexus Crystal of the classic tables. d.names, when there, is the authority.
local BUILTIN_MATS = {
  [10940] = true, [11083] = true, [11137] = true, [11176] = true, [16204] = true,           -- dusts
  [10938] = true, [10939] = true, [10998] = true, [11082] = true, [11134] = true,           -- essences
  [11135] = true, [11174] = true, [11175] = true, [16202] = true, [16203] = true,
  [10978] = true, [11084] = true, [11138] = true, [11139] = true, [11177] = true,           -- shards
  [11178] = true, [14343] = true, [14344] = true, [20725] = true,                           -- and Nexus Crystal
}

local function Materials()
  local P = ns.prices      -- the table itself, not its auction prices: no age limit applies
  local d = type(P) == "table" and P.d or nil
  local names = type(d) == "table" and d.names or nil
  if type(names) == "table" and next(names) ~= nil then return names end
  return BUILTIN_MATS
end

-- The loot as { {id=, count=}, ... } when it is enchanting materials only, else nil.
local function MaterialsOnly(items, money)
  if (tonumber(money) or 0) > 0 or type(items) ~= "table" then return nil end
  local mats = Materials()
  local out, byId = {}, {}
  for _, it in ipairs(items) do
    local id = type(it) == "table" and tonumber(it.id) or nil
    if not id or not mats[id] then return nil end
    local n = tonumber(it.count) or 1
    if byId[id] then
      byId[id].count = byId[id].count + n
    else
      byId[id] = { id = id, count = n }
      out[#out + 1] = byId[id]
    end
  end
  if #out == 0 then return nil end
  return out
end

-- The contract's fields of a bag entry (plus name, bag and slot, which are not written).
local function Input(e, via)
  local f = e.facts
  return {
    item = e.id, link = (e.suffix ~= 0) and e.link or nil, ilvl = f.ilvl, req = f.req, q = f.q,
    class = f.class, sub = f.sub, via = via, name = e.name, bag = e.bag, slot = e.slot,
  }
end

-- Disenchantable items counted by item and random suffix (identical items give identical records).
local function CountItems()
  local counts = {}
  for _, e in ipairs(ns.DisenchantableBagItems()) do
    local k = e.id .. ":" .. e.suffix
    local c = counts[k]
    if c then c.count = c.count + e.count else counts[k] = { count = e.count, entry = e } end
  end
  return counts
end

local armed   -- { input =, bag =, slot =, link =, gt = }: the button's chosen item, just before its click
local cast    -- the Disenchant cast being followed: { guid =, gt =, target =, input =, snap =, done =, out = }

-- Called from the Disenchant button's PreClick with the chosen bag entry (DisenchantPanel.lua).
function ns.DisenchantArm(e)
  if type(e) ~= "table" or not e.facts then
    armed = nil
    return
  end
  if ns.NoteItem then ns.NoteItem(e.id, e.link) end
  armed = { input = Input(e, "button"), bag = e.bag, slot = e.slot, link = e.link, gt = GetTime() }
end

-- A manual cast: the bag item whose name is the cast's target, when exactly one matches (or exactly one
-- of the matches is locked by the cast).
local function MatchByName(target)
  if not target then return nil end
  local hits, locked = {}, {}
  for _, e in ipairs(ns.DisenchantableBagItems()) do
    if e.name == target then
      hits[#hits + 1] = e
      if e.locked then locked[#locked + 1] = e end
    end
  end
  if #hits == 1 then return Input(hits[1], "manual") end
  if #locked == 1 then return Input(locked[1], "manual") end
  return nil
end

-- A manual cast: the one disenchantable item that left the bags since the cast was sent.
-- Returns input, or nil and how many units left (0: not yet; more than 1: can't tell).
local function Disappeared(c)
  local now = CountItems()
  local gone, total = nil, 0
  for k, s in pairs(c.snap) do
    local left = s.count - (now[k] and now[k].count or 0)
    if left > 0 then
      total = total + left
      gone = s.entry
    end
  end
  if total ~= 1 then return nil, total end
  if c.target and gone.name ~= c.target then return nil, 2 end   -- contradicts the cast's own target
  return Input(gone, "manual"), 1
end

local function Write(c)
  local i = c.input
  ns.Add("disenchant", {
    item = i.item, link = i.link, ilvl = i.ilvl, req = i.req, q = i.q, class = i.class, sub = i.sub,
    via = i.via, out = c.out,
  })
  c.recorded = true
end

-- The cast succeeded and its loot was read.
local function Finish(c)
  if ns.OnDisenchantLoot then ns.Safe("disenchant:next", ns.OnDisenchantLoot, c) end
  if not c.input and c.snap then
    local input, gone = Disappeared(c)
    if input then
      c.input = input
    elseif gone == 0 then
      c.waitBags = true    -- the item is still listed; BAG_UPDATE_DELAYED settles it
      return
    end
  end
  if c.input then Write(c) end
  if cast == c then cast = nil end
end

local function SameCast(c, guid)
  return c and (not c.guid or not guid or c.guid == guid)
end

ns.On("UNIT_SPELLCAST_SENT", function(_, unit, target, castGUID, spellID)
  if ns.plain(unit) ~= "player" or ns.num(spellID) ~= DISENCHANT then return end
  local gt = GetTime()
  local c = { guid = ns.str(castGUID), gt = gt, target = ns.str(target) }
  local a = armed
  armed = nil
  if a and gt - a.gt <= ARM_WINDOW then
    -- The button's cast: certain only while the slot still holds the chosen item and the game's target
    -- name (when it gives one) is that item's. Anything else writes nothing.
    local now = ns.DisenchantableAt(a.bag, a.slot)
    if now and now.link == a.link and (not c.target or c.target == a.input.name) then
      c.input = a.input
    end
  else
    c.input = MatchByName(c.target)
    if not c.input then c.snap = CountItems() end
  end
  cast = c
end, "player")

local function CastStopped(_, unit, castGUID, spellID)
  if ns.plain(unit) ~= "player" or ns.num(spellID) ~= DISENCHANT then return end
  local c = cast
  if not SameCast(c, ns.str(castGUID)) or c.done then return end   -- a late failure of another press
  cast = nil
end
ns.On("UNIT_SPELLCAST_FAILED", CastStopped, "player")
ns.On("UNIT_SPELLCAST_INTERRUPTED", CastStopped, "player")

ns.On("UNIT_SPELLCAST_SUCCEEDED", function(_, unit, castGUID, spellID)
  if ns.plain(unit) ~= "player" or ns.num(spellID) ~= DISENCHANT then return end
  local c = cast
  if not SameCast(c, ns.str(castGUID)) or c.done then return end   -- some casts report twice
  local gt = GetTime()
  if gt - c.gt > CAST_MAX then
    cast = nil
    return
  end
  c.done = gt
  if c.out then
    if gt - c.lootGT <= LOOT_BEFORE then Finish(c) else cast = nil end
  end
end, "player")

-- Gather.lua hands over every loot window it read (after writing its `loot` event).
function ns.DisenchantLootRead(items, money, gt)
  local c = cast
  if not c or c.out then return end
  gt = gt or GetTime()
  if c.done then
    if gt - c.done > LOOT_AFTER then
      cast = nil
      return
    end
  elseif gt - c.gt > CAST_MAX then
    cast = nil
    return
  end
  local out = MaterialsOnly(items, money)
  if not out then return end   -- not this cast's loot (a clam, a corpse, money): keep waiting
  c.out, c.lootGT = out, gt
  if c.done then Finish(c) end
end

ns.On("BAG_UPDATE_DELAYED", function()
  local c = cast
  if not c or not c.waitBags then return end
  if GetTime() - c.done > BAG_AFTER then
    cast = nil
    return
  end
  local input, gone = Disappeared(c)
  if input then
    c.input = input
    Write(c)
    cast = nil
  elseif gone > 1 then
    cast = nil
  end
end)
