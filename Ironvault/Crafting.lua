--[[
Ironvault - Crafting.lua

Crafting cost and profit for the recipe selected in the profession window, from Prices.lua.

  Craft cost   each required reagent at the cheaper of a merchant's price and the AH's lowest buyout now.
               A reagent with none listed now is priced at its 7-day median low, and the source says so.
               A reagent with no price at all makes the cost "incomplete" (and no profit is shown).
  Profit       the result's lowest buyout now (else its 7-day median low) x the recipe's average yield,
               less the AH cut at your house, minus the craft cost. These are asks seen on the AH, not
               what the item will sell for; the posting deposit (refunded on a sale) is left out.

Shown in two places: lines in the result's tooltip (Tooltip.lua) and a short text under the reagents on
the recipe page (below).

SAFETY: display only, within the rules in Core.lua and docs/addon-format.md.
  * Reads the recipe with C_TradeSkillUI.GetRecipeSchematic, a plain getter the addon already uses
    (State.lua). Nothing is crafted, queued, bought or searched.
  * The recipe page text: one frame of this addon, a child of Blizzard's recipe form with one
    FontString in it. It never has a script, takes no mouse input and changes nothing of Blizzard's.
    The form's Init (called when a recipe is shown) gets one hooksecurefunc POST-hook (ns.Hook) that
    only updates that text.
]]

local _, ns = ...
ns.loaded["Crafting.lua"] = true

local floor = math.floor

-- Copper per unit to buy a reagent, and where: "vendor", "AH" (lowest now) or "AH 7d" (none listed now,
-- so the 7-day median low). nil when nothing is known.
function ns.BuyPrice(P, id)
  local ah, src
  local m, typical, units, known = ns.ItemPrices(P, id)
  if known then
    if m and units > 0 then ah, src = m, "AH" elseif typical then ah, src = typical, "AH 7d" end
  end
  local vendor = ns.VendorPrice(P, id)
  if vendor and (not ah or vendor <= ah) then return vendor, "vendor" end
  return ah, src
end

-- {cost, missing, estimated, reagents = {{id, count, price, src}}, output, yield, cut, value, profit}
-- for a recipe, or nil when there are no prices or the recipe has no required reagents.
function ns.RecipeCost(recipeID)
  if not (ns.Prices and ns.ItemPrices and ns.VendorPrice) then return nil end   -- Tooltip.lua missing
  local P = ns.Prices()
  local api = C_TradeSkillUI
  if not P or not recipeID or not (api and api.GetRecipeSchematic) then return nil end
  local s = api.GetRecipeSchematic(recipeID, false)
  if type(s) ~= "table" or type(s.reagentSlotSchematics) ~= "table" then return nil end

  local r = { reagents = {}, cost = 0, missing = 0, estimated = 0, cut = tonumber(P.cut) or 0.05 }
  for _, slot in ipairs(s.reagentSlotSchematics) do
    local reagent = type(slot.reagents) == "table" and slot.reagents[1] or nil
    local id = reagent and ns.num(reagent.itemID)
    local qty = ns.num(slot.quantityRequired)
    if id and qty and qty > 0 and slot.required ~= false then
      local price, src = ns.BuyPrice(P, id)
      r.reagents[#r.reagents + 1] = { id = id, count = qty, price = price, src = src }
      if price then
        r.cost = r.cost + price * qty
        if src == "AH 7d" then r.estimated = r.estimated + 1 end
      else
        r.missing = r.missing + 1
      end
    end
  end
  if #r.reagents == 0 then return nil end

  local out = ns.num(s.outputItemID)
  if out and out > 0 then
    r.output = out
    local lo = ns.num(s.quantityMin) or 1
    local hi = ns.num(s.quantityMax) or lo
    r.yield = (lo + hi) / 2
    local m, typical, units, known = ns.ItemPrices(P, out)
    local each
    if known then
      if m and units > 0 then
        each = m
      elseif typical then
        each, r.valueEstimated = typical, true
      end
    end
    if each then
      r.value = each * r.yield * (1 - r.cut)
      if r.missing == 0 then r.profit = r.value - r.cost end
    end
  end
  return r
end

---------------------------------------------------------------------------------------------------
-- Text on the recipe page
---------------------------------------------------------------------------------------------------

local panel, text

local function Place(form)
  panel:ClearAllPoints()
  local below = form.Reagents
  local opt = form.OptionalReagents
  if below and opt and opt:IsShown() and opt:GetBottom() and below:GetBottom()
      and opt:GetBottom() < below:GetBottom() then
    below = opt
  end
  if below then
    panel:SetPoint("TOPLEFT", below, "BOTTOMLEFT", 0, -6)
  else
    panel:SetPoint("BOTTOMLEFT", form, "BOTTOMLEFT", 20, 40)
  end
  panel:SetPoint("RIGHT", form, "RIGHT", -20, 0)     -- stay inside the form; longer lines wrap
end

local function Colour(c, hex) return "|cff" .. hex .. c .. "|r" end

-- The crafting_text setting (Settings.lua); on when that file isn't there.
local function TextEnabled()
  return not (ns.Setting and ns.Setting("crafting_text") == false)
end

local function Update(form, recipeInfo)
  if not panel then return end
  if not TextEnabled() then
    panel:Hide()
    return
  end
  if type(recipeInfo) ~= "table" and form.GetRecipeInfo then recipeInfo = form:GetRecipeInfo() end
  local id = type(recipeInfo) == "table" and ns.num(recipeInfo.recipeID) or nil
  local r = id and ns.RecipeCost(id)
  if not r then
    panel:Hide()
    return
  end
  local _, age = ns.Prices()
  -- One figure per line, so nothing runs past the window.
  local lines = {
    Colour("Ironvault", "8cc7ff") .. Colour("  (AH prices " .. ns.AgeText(age) .. ")", "999999"),
    "Cost: " .. ns.Money(r.cost) .. (r.missing > 0 and Colour("  incomplete", "ff9933") or ""),
  }
  if r.value then
    lines[#lines + 1] = string.format("Sells for: %s after %d%% AH cut", ns.Money(r.value), floor(r.cut * 100 + 0.5))
  end
  if r.profit then
    lines[#lines + 1] = "Profit: " .. Colour(ns.Money(r.profit), r.profit >= 0 and "33ff33" or "ff4d4d")
  end
  local notes = {}
  if r.missing > 0 then notes[#notes + 1] = string.format("%d reagent(s) without a price", r.missing) end
  if r.estimated > 0 then notes[#notes + 1] = string.format("%d reagent(s) at 7-day median", r.estimated) end
  if r.valueEstimated then notes[#notes + 1] = "result at 7-day median (none listed)" end
  if r.output and not r.value then notes[#notes + 1] = "no AH price for the result" end
  if #notes > 0 then lines[#lines + 1] = Colour(table.concat(notes, "; "), "999999") end
  text:SetText(table.concat(lines, "\n"))
  Place(form)
  panel:SetHeight(text:GetStringHeight() + 2)
  panel:Show()
end

local attached = false
local function Attach()
  if attached then return end
  local page = ProfessionsFrame and ProfessionsFrame.CraftingPage
  local form = page and page.SchematicForm
  if not (form and type(form.Init) == "function") then return end
  attached = true
  panel = CreateFrame("Frame", nil, form)     -- unnamed, no scripts, no mouse
  panel:SetHeight(60)
  panel:EnableMouse(false)
  text = panel:CreateFontString(nil, "OVERLAY", "GameFontHighlightSmall")
  text:SetPoint("TOPLEFT")
  text:SetPoint("TOPRIGHT")
  text:SetJustifyH("LEFT")
  text:SetWordWrap(true)
  text:SetSpacing(2)
  panel:Hide()
  -- Like the tooltip, a failure is logged once per session so it can't push out other errors.
  local failed = false
  ns.Hook(form, "Init", function(self, recipeInfo)
    local ok, err = pcall(Update, self, recipeInfo)
    if not ok then
      panel:Hide()
      if not failed then
        failed = true
        ns.LogError("crafting", err)
      end
    end
  end)
end

-- Blizzard_Professions loads on demand, the first time a profession window opens.
ns.On("ADDON_LOADED", function(_, name)
  if name == "Blizzard_Professions" then Attach() end
end)
ns.On("PLAYER_LOGIN", function() Attach() end)

-- Switching the text off hides it at once; switching it on shows it from the next recipe shown.
if type(ns.OnSettingChanged) == "function" then
  ns.OnSettingChanged("crafting_text", function(value)
    ns.Safe("crafting:setting", function()
      if value == false and panel then panel:Hide() end
    end)
  end)
end
