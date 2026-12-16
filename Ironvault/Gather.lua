--[[
Ironvault - Gather.lua

Loot windows (nodes, mobs, fishing, containers), crafts and the spell that preceded them.
Skill-ups themselves are detected in State.lua (ns.ScanProfessions) and tagged with the spell and
loot recorded here.

Passive only: it reads the loot window the player opened. It never loots, never casts. Each loot window
is also handed to Disenchant.lua, which records it as a `disenchant` event when it is a Disenchant
cast's loot.
]]

local addonName, ns = ...
ns.loaded["Gather.lua"] = true

-- Everything here needs State.lua (loaded before this file). Without it (an update's file not loaded yet,
-- Core.lua's file check) loot and craft recording stay off until the game restarts.
if not (ns.NoteItem and ns.RetagSkills) then return end

local lastCast   -- castGUID of the last player spell seen (some casts report twice)
local lastLootEv, lastLootGT

---------------------------------------------------------------------------------------------------
-- Spells
---------------------------------------------------------------------------------------------------

local function SpellName(id)
  if C_Spell and C_Spell.GetSpellName then
    local ok, name = pcall(C_Spell.GetSpellName, id)
    if ok and ns.str(name) then return name end
  end
  if GetSpellInfo then
    local ok, name = pcall(GetSpellInfo, id)
    if ok and type(name) == "string" and name ~= "" then return name end
  end
  return nil
end

local function ProfessionSkill(profName)
  local c = ns.char
  if not (c and type(c.professions) == "table") then return nil end
  for _, p in ipairs(c.professions) do
    if p.name == profName then return p.skill end
  end
  return nil
end

-- Every spell the player finishes casting: remembered for 3 seconds (to tag loot and skill-ups) and,
-- when it is a recipe in the cached recipe books, written as a craft event.
ns.On("UNIT_SPELLCAST_SUCCEEDED", function(_, unit, castGUID, spellID)
  if ns.plain(unit) ~= "player" then return end
  spellID = ns.num(spellID)
  if not spellID then return end
  castGUID = ns.str(castGUID)
  if castGUID and castGUID == lastCast then return end
  lastCast = castGUID

  local gt = GetTime()
  ns.lastSpell = { id = spellID, gt = gt }

  local hit = ns.recipeBySpell[spellID]
  if hit then
    ns.Add("craft", {
      spell = spellID, name = hit.rec.name, profession = hit.prof,
      difficulty = hit.rec.difficulty, skill = ProfessionSkill(hit.prof),
    })
  end

  -- A gather spell can finish a moment after its loot window opened: tag that loot too.
  if lastLootEv and not lastLootEv.spell and gt - lastLootGT <= 1 then
    lastLootEv.spell = spellID
    lastLootEv.spell_name = SpellName(spellID)
  end
  ns.RetagSkills()
end, "player")

---------------------------------------------------------------------------------------------------
-- Loot
---------------------------------------------------------------------------------------------------

-- "%d Gold" -> "(%d+) Gold": the client's own coin words, so loot money text can be read in any language.
local function CoinPattern(fmt)
  if type(fmt) ~= "string" then return nil end
  local PH = "\1"
  local s = fmt:gsub("%%d", PH)
  s = s:gsub("[%^%$%(%)%%%.%[%]%*%+%-%?]", "%%%0")
  s = s:gsub(PH, "(%%d+)")
  return s
end

local coinPatterns
local function MoneyFromText(text)
  if not coinPatterns then
    coinPatterns = {
      { pattern = CoinPattern(GOLD_AMOUNT), value = 10000 },
      { pattern = CoinPattern(SILVER_AMOUNT), value = 100 },
      { pattern = CoinPattern(COPPER_AMOUNT), value = 1 },
    }
  end
  local total, found = 0, false
  for _, p in ipairs(coinPatterns) do
    if p.pattern then
      local n = text:match(p.pattern)
      if n then
        total = total + tonumber(n) * p.value
        found = true
      end
    end
  end
  if found then return total end
  return nil
end

local LOOT_ITEM = (Enum and Enum.LootSlotType and Enum.LootSlotType.Item) or 1
local LOOT_MONEY = (Enum and Enum.LootSlotType and Enum.LootSlotType.Money) or 2

local lootOpen, lootGT = false, 0

local function RecordLoot()
  local gt = GetTime()
  -- LOOT_READY and LOOT_OPENED both fire for one window: the second one is ignored.
  if lootOpen and gt - lootGT < 2 then return end
  if not GetNumLootItems then return end
  local okN, n = pcall(GetNumLootItems)
  n = okN and ns.num(n) or 0
  if n <= 0 then return end

  local items, money = {}, 0
  local firstGuid
  for slot = 1, n do
    local okT, slotType = pcall(GetLootSlotType, slot)
    slotType = okT and ns.num(slotType) or nil
    local okI, _, name, quantity = pcall(GetLootSlotInfo, slot)
    if slotType == LOOT_MONEY then
      local text = okI and ns.str(name) or nil
      local amount = text and MoneyFromText(text) or nil
      if amount then money = money + amount end
    elseif slotType == nil or slotType == LOOT_ITEM then
      local okL, link = pcall(GetLootSlotLink, slot)
      link = okL and ns.str(link) or nil
      local id = ns.LinkItemID(link)
      if id then
        ns.NoteItem(id, link)
        local out = { id = id, count = ns.num(quantity) or 1 }
        if ns.LinkSuffix(link) ~= 0 then out.link = link end
        items[#items + 1] = out
      end
    end
    if not firstGuid then
      -- GetLootSourceInfo returns guid1, quantity1, guid2, quantity2, ...
      local r = { pcall(GetLootSourceInfo, slot) }
      if r[1] then firstGuid = ns.str(r[2]) end
    end
  end
  if #items == 0 and money == 0 then return end

  -- node = a GameObject (ore vein, herb, chest), mob = a creature corpse, item = a container item
  local src, obj = "other", nil
  local prefix = firstGuid and firstGuid:match("^(%a+)%-") or nil
  if prefix == "GameObject" then
    src, obj = "node", ns.GuidID(firstGuid)
  elseif prefix == "Creature" or prefix == "Vehicle" then
    src, obj = "mob", ns.GuidID(firstGuid)
  elseif prefix == "Item" then
    src = "item"
  end
  if IsFishingLoot then
    local okF, fishing = pcall(IsFishingLoot)
    if okF and fishing == true then src = "fishing" end
  end

  local spell = ns.lastSpell
  local spellID, spellName
  if spell and gt - spell.gt <= 3 then
    spellID = spell.id
    spellName = SpellName(spellID)
  end

  local map, x, y = ns.Position()
  local ev = ns.Add("loot", {
    src = src, obj = obj, spell = spellID, spell_name = spellName,
    map = map, x = x, y = y, items = items, money = money,
  })
  lootOpen, lootGT = true, gt
  lastLootEv, lastLootGT = ev, gt
  ns.lastLoot = { gt = gt, src = src }
  ns.RetagSkills()
  -- Disenchant.lua decides whether this window is a Disenchant cast's loot (its `disenchant` event).
  if ns.DisenchantLootRead then ns.Safe("disenchant:loot", ns.DisenchantLootRead, items, money, gt) end
end

ns.On("LOOT_READY", RecordLoot)    -- clients that have it fire this first
ns.On("LOOT_OPENED", RecordLoot)
ns.On("LOOT_CLOSED", function() lootOpen = false end)
