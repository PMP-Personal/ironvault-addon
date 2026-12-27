--[[
Ironvault - RankBars.lua

When you learn a higher rank of a spell, the action bar buttons holding the rank you had until now get the
new one, and one chat line says so. Setting: rank_bars.

Only the rank that was your highest is replaced. A lower rank kept on purpose (a cheap heal beside the big
one) stays, and so do macros. Buttons that were already out of date before you learned the rank stay too.
The pet bar follows the pet by itself.

SAFETY (Blizzard's terms come first; Core.lua's rules). It acts without a click on one of the addon's own
buttons: exception decided on 22 Dec 2026 (recorded in the project rules).
  * It runs only after the player learns a spell (LEARNED_SPELL_IN_SKILL_LINE), and only puts a spell the
    player knows where a lower rank of the same spell was. It never casts, never adds, moves or clears a
    button, and never learns or buys anything.
  * Never in combat and never with something on the cursor: it waits until both are over.
  * PickupSpell and PlaceAction are the game's own addon functions for this; several rank addons do the same.
]]

local _, ns = ...
ns.loaded["RankBars.lua"] = true

local MAX_SLOT = 180
-- The one spell whose higher rank has another name: Dire Bear Form is the next Bear Form.
local SAME_AS = { [9634] = 5487 }

local top                -- spell name -> spell ID of the highest rank known; nil until the first read
local learned = {}       -- spell IDs the game said were learned and the spellbook hasn't shown yet
local pending = {}       -- old spell ID -> new spell ID, waiting to go on the bars

-- Reads the spellbook. Returns the highest ranks by name, and the lower ranks as a set of spell IDs.
local function ReadBook()
  local best, lower = {}, {}
  local SB, BANK = C_SpellBook, Enum.SpellBookSpellBank.Player
  for line = 1, SB.GetNumSpellBookSkillLines() or 0 do
    local info = SB.GetSpellBookSkillLineInfo(line)
    if info and not info.offSpecID then
      for slot = info.itemIndexOffset + 1, info.itemIndexOffset + info.numSpellBookItems do
        local item = SB.GetSpellBookItemInfo(slot, BANK)
        local id = item and item.itemType == Enum.SpellBookItemType.Spell and not item.isPassive
          and ns.num(item.spellID)
        if id then
          if SB.IsSpellBookItemLowRank(slot, BANK) then
            lower[id] = true
          else
            local name = ns.str(C_Spell.GetSpellName(SAME_AS[id] or id))
            if name then best[name] = id end
          end
        end
      end
    end
  end
  return best, lower
end

-- Puts one spell on one slot. False when the game didn't hand us the spell.
local function Put(slot, id)
  C_Spell.PickupSpell(id)
  local kind, _, _, got = GetCursorInfo()
  if kind ~= "spell" or (ns.num(got) and got ~= id) then
    ClearCursor()
    return false
  end
  PlaceAction(slot)
  ClearCursor()                              -- the old rank is on the cursor now
  return true
end

local function Apply()
  if not next(pending) then return end
  if not ns.Setting("rank_bars") then
    pending = {}
    return
  end
  -- PLAYER_REGEN_ENABLED and CURSOR_CHANGED below try again.
  if InCombatLockdown() or GetCursorInfo() then return end
  local work, counts = pending, {}
  pending = {}
  for slot = 1, MAX_SLOT do
    local kind, id = GetActionInfo(slot)
    local new = kind == "spell" and ns.num(id) and work[id]
    if new and Put(slot, new) then counts[new] = (counts[new] or 0) + 1 end
  end
  for id, n in pairs(counts) do
    local rank = ns.str(C_Spell.GetSpellSubtext(id))
    ns.ChatLine(("Ironvault: %s%s is now on your bars (%d button%s)."):format(
      ns.str(C_Spell.GetSpellName(id)) or "The new rank", rank and (" (" .. rank .. ")") or "",
      n, n == 1 and "" or "s"))
  end
end

local function Check()
  local best, lower = ReadBook()
  if not next(best) then return end          -- not loaded yet
  for name, id in pairs(best) do
    local old = top and top[name]
    if old and old ~= id and learned[id] and (lower[old] or C_SpellBook.IsSpellKnown(old)) then
      for from, to in pairs(pending) do      -- a second rank learned before the first was placed
        if to == old then pending[from] = id end
      end
      pending[old] = id
    end
    learned[id] = nil
  end
  for id in pairs(lower) do learned[id] = nil end
  top = top or {}
  for name, id in pairs(best) do top[name] = id end
  Apply()
end

-- Half a second later, once, however many spells were learned: the spellbook is up to date by then.
local function Queue() ns.Debounce("rank_bars", 0.5, Check) end

ns.On("PLAYER_ENTERING_WORLD", Queue)
ns.On("SPELLS_CHANGED", Queue)
ns.On("LEARNED_SPELL_IN_SKILL_LINE", function(_, id)
  id = ns.num(id)
  if id then learned[id] = true end
  Queue()
end)
ns.On("PLAYER_REGEN_ENABLED", Apply)
ns.On("CURSOR_CHANGED", function()
  if next(pending) then ns.Debounce("rank_bars_cursor", 0.1, Apply) end
end)
