--[[
Ironvault - Tooltip.lua

Adds Ironvault's auction house prices to item tooltips. The prices are in Prices.lua, which the Ironvault
desktop tool rewrites after every hourly Blizzard feed. The game loads it at login or /reload, so the
prices are as fresh as the last /reload; the first line shows how old the snapshot is. After a full scan
in this session (FullScan.lua, ns.sessionScan) the lowest buyout comes from that scan instead, and the
first line says "your scan" and shows the scan's age.

What the lines mean (AH figures are observed asks on the auction house, never sale prices). The prices are
Blizzard API auction data (credited in the settings panel and on the Sell tab); the header shows their age
only once they are 2 hours old or more.
  Best: ...          the best way to get rid of the item: Vendor (what a merchant pays, certain), Auction
                     (the lowest ask less the AH cut; only when it beats the vendor by more than the deposit,
                     which is ASSUMED to be 20% of the vendor price) or Disenchant (the assumed value). Advice
                     from asks, not from sales: whether it sells is not known here.
  Auction            the cheapest buyout per unit now (your scan this session, else Prices.lua), with how
                     many are listed and the 7-day median of the hourly cheapest buyout
  This suffix        the cheapest listing of the same random suffix ("of the Bear"). Matching the link's
                     suffix id to the feed's is an assumption, so the line says "assumed" (not for your
                     own scan, which keys by the link's own suffix id).
  A merchant sells   what a merchant charges per unit (observed in game, else Blizzard's base price)
  Disenchant         expected value of disenchanting and what one disenchant gives (Disenchant.lua): from an
                     ASSUMED table, labelled "(assumed)" or "(assumed, N of yours)", or from your own
                     recorded disenchants once a band has enough of them, "(from N of yours)". An orange
                     "table wrong here?" line counts your results the table says that band can't give.
  Craft cost/Profit  on the result of a recipe in the profession window (see Crafting.lua)
  Uses (2.2.0)       right under the header: why keep the item (Verdict.lua): quests, professions, gear,
                     uses, your own Keep/Toss mark. At most 4 lines; hold Shift for all. When something
                     wants the item the header says "Keep: quest" / "Keep: Tailoring" / "Keep: your mark"
                     instead of "Best: ...", and a Toss mark adds "(marked Toss)". The other account's
                     characters (2.4.0) only with uses_other_account on (default off).

Ironvault shows its own "Vendor" line, in line with Auction and Disenchant, and (tooltip_hide_sell,
15 Dec 2026) the game's own "Sell Price" line is not drawn on GameTooltip / ItemRefTooltip.
Each block can be switched off in the settings (tooltip_prices, tooltip_best, tooltip_disenchant,
tooltip_uses, tooltip_hide_sell, uses_other_account).

SAFETY: display only, within the rules in Core.lua and docs/addon-format.md.
  * One TooltipDataProcessor.AddTooltipPostCall callback: the documented way for addons to add lines to
    item tooltips. It only calls AddLine/AddDoubleLine on the tooltip being shown. Nothing is hooked,
    replaced, queried, clicked or sent.
  * One TooltipDataProcessor.AddLinePreCall callback for the SellPrice line type: the documented way to
    handle a tooltip line yourself. Returning true tells the game the line is handled, so it skips drawing
    it; no Blizzard frame or function is changed. Only on GameTooltip / ItemRefTooltip, with the setting on.
  * Reads only ns.prices (Prices.lua), ns.sessionScan, the tooltip's own item and getter, the item's
    cached info (C_Item.GetItemInfo), a bag slot's stack count, for a recipe result that recipe's
    schematic (C_TradeSkillUI.GetRecipeSchematic, via Crafting.lua), and the item's verdict (Verdict.lua).
  * Shows no Blizzard API data older than 28 days, and nothing when the tooltip is forbidden.
]]

local _, ns = ...
ns.loaded["Tooltip.lua"] = true

local MAX_AGE = 28 * 86400            -- Blizzard API data is not shown past this (terms: 30 days)
local STALE = 2 * 3600                -- age shown in orange from here
local OLD = 24 * 3600                 -- and in red from here
local LABEL_R, LABEL_G, LABEL_B = 0.55, 0.78, 1.0
local GREY = 0.6

local floor, abs, tonumber, tostring = math.floor, math.abs, tonumber, tostring

---------------------------------------------------------------------------------------------------
-- Shared helpers (Crafting.lua, Disenchant.lua and the auction tabs use these too)
---------------------------------------------------------------------------------------------------

-- ns.Money and ns.AgeText live in Core.lua since 2.4.0 (Core.lua always loads, see its "Files").

-- The price data and its age in seconds, or nil when there is none, it is a format this addon doesn't
-- know (2 and 3 are read), or it is too old to show.
function ns.Prices()
  local P = ns.prices
  if type(P) ~= "table" or type(P.i) ~= "table" or not tonumber(P.at) then return nil end
  local format = tonumber(P.format)
  if format and (format < 2 or format > 3) then return nil end
  local now = ns.now()
  local made = tonumber(P.made)
  if made and now - made > MAX_AGE then return nil end
  local age = now - P.at
  if age > MAX_AGE then return nil end
  if age < 0 then age = 0 end           -- this PC's clock a little behind the feed's
  return P, age
end

-- "min,typical,units" -> min|nil, typical|nil, units, true (nothing when the item isn't in the file)
function ns.ItemPrices(P, id)
  local raw = P.i[id]
  if not raw then return nil end
  local m, t, n = raw:match("^(%d*),(%d*),(%d*)$")
  if not m then return nil end
  return tonumber(m), tonumber(t), tonumber(n) or 0, true
end

-- What a merchant charges per unit, or nil.
function ns.VendorPrice(P, id)
  local v = type(P.v) == "table" and P.v[id] or nil
  if type(v) == "number" and v > 0 then return v end
  return nil
end

-- Cheapest listing of the same random suffix in Prices.lua: min, units, or nil. Ids are compared
-- without sign (see analysis/suffix.py). That the link's suffix id is the feed's rand is ASSUMED.
function ns.SuffixPrices(P, id, suffix)
  local raw = type(P.s) == "table" and P.s[id] or nil
  if not raw or not suffix or suffix == 0 then return nil end
  local want = abs(suffix)
  for r, m, n in raw:gmatch("(%-?%d+):(%d+):(%d+)") do
    if abs(tonumber(r)) == want then return tonumber(m), tonumber(n) end
  end
  return nil
end

-- This session's full scan entry: min, units, at, or nil. Keys as IronvaultDB.scan: "<id>", or
-- "<id>:r<suffix>" with the link's suffix id (its sign as in the link; the other sign is tried too).
local function ScanEntry(id, suffix)
  local S = ns.sessionScan
  if type(S) ~= "table" or type(S.items) ~= "table" then return nil end
  local e
  if suffix then
    e = S.items[id .. ":r" .. suffix] or S.items[id .. ":r" .. (-suffix)]
  else
    e = S.items[tostring(id)]
  end
  if type(e) ~= "table" then return nil end
  local m = tonumber(e.min)
  if not m or m <= 0 then return nil end
  return m, tonumber(e.units) or 0, tonumber(S.at)
end

-- The current lowest buyout per unit of an item (or of one random suffix of it):
--   min, units, at, src, fromSession
-- src is "scan" when it comes from a full scan (this session's, or the one Prices.lua was made from)
-- and "feed" for the hourly Blizzard feed; fromSession is true for this session's scan. A key this
-- session's scan doesn't have falls back to Prices.lua. nil when nothing is listed or known.
function ns.CurrentLowest(id, suffix)
  id = tonumber(id)
  if not id then return nil end
  suffix = tonumber(suffix)
  if suffix == 0 then suffix = nil end
  local m, n, at = ScanEntry(id, suffix)
  if m then return m, n, at, "scan", true end
  local P = ns.Prices()
  if not P then return nil end
  local src = (P.src == "scan") and "scan" or "feed"
  if suffix then
    local sm, sn = ns.SuffixPrices(P, id, suffix)
    if sm then return sm, sn or 0, P.at, src, false end
    return nil
  end
  local pm, _, units = ns.ItemPrices(P, id)
  if pm and units and units > 0 then return pm, units, P.at, src, false end
  return nil
end

-- The 7-day median of the hourly cheapest buyout (always from the feed), or nil.
function ns.Median7(id)
  id = tonumber(id)
  local P = id and ns.Prices()
  if not P then return nil end
  local _, typical = ns.ItemPrices(P, id)
  return typical
end

-- What a merchant pays you per unit (the game's sell price), or nil when it can't be sold to one or
-- the client hasn't cached the item yet (then the price State.lua recorded earlier, if any).
function ns.VendorSellPrice(id)
  id = tonumber(id)
  if not id then return nil end
  local fn = (C_Item and C_Item.GetItemInfo) or GetItemInfo
  local sell
  if fn then
    local ok, name, _, _, _, _, _, _, _, _, _, price = pcall(fn, id)
    if ok and ns.str(name) then
      sell = ns.num(price) or 0
    end
  end
  if sell == nil and ns.db and type(ns.db.items) == "table" then
    local rec = ns.db.items[id]
    sell = type(rec) == "table" and ns.num(rec.sell) or nil
  end
  if sell and sell > 0 then return sell end
  return nil
end

---------------------------------------------------------------------------------------------------
-- Tooltip lines
---------------------------------------------------------------------------------------------------

-- A setting from Settings.lua; true when that file isn't there or fails.
local function Enabled(key)
  local get = ns.Setting
  if type(get) ~= "function" then return true end
  local ok, v = pcall(get, key)
  return not ok or v ~= false
end

local function AgeColour(age)
  if age >= OLD then return 1, 0.3, 0.3 end
  if age >= STALE then return 1, 0.6, 0.2 end
  return GREY, GREY, GREY
end

local function TooltipInfo(tooltip)
  local info = tooltip.info or tooltip.processingInfo
  if type(info) ~= "table" or type(info.getterArgs) ~= "table" then return nil end
  return info
end

-- Stack size when the tooltip is for a bag slot, else 1.
local function StackCount(info)
  if not info or info.getterName ~= "GetBagItem" then return 1 end
  local bag, slot = ns.num(info.getterArgs[1]), ns.num(info.getterArgs[2])
  if not bag or not slot or not (C_Container and C_Container.GetContainerItemInfo) then return 1 end
  local ci = C_Container.GetContainerItemInfo(bag, slot)
  return (ci and ns.num(ci.stackCount)) or 1
end

-- The recipe whose result this tooltip shows (the profession window's output icon), or nil.
local function RecipeOf(info)
  if not info or info.getterName ~= "GetRecipeResultItem" then return nil end
  return ns.num(info.getterArgs[1])
end

local function ItemName(id)
  local name = C_Item and C_Item.GetItemNameByID and ns.str(C_Item.GetItemNameByID(id))
  return name or ("item " .. id)
end

local function AddCraftLines(tooltip, r)
  if r.missing > 0 then
    tooltip:AddDoubleLine("  Craft cost (incomplete)", ns.Money(r.cost), 1, 1, 1, 1, 0.6, 0.2)
  else
    tooltip:AddDoubleLine("  Craft cost (AH/vendor)", ns.Money(r.cost), 1, 1, 1, 1, 1, 1)
  end
  for _, g in ipairs(r.reagents) do
    local left = string.format("    %dx %s (%s)", g.count, ItemName(g.id), g.src or "no price")
    if g.price then
      tooltip:AddDoubleLine(left, ns.Money(g.price * g.count), GREY, GREY, GREY, GREY, GREY, GREY)
    else
      tooltip:AddDoubleLine(left, "?", GREY, GREY, GREY, 1, 0.6, 0.2)
    end
  end
  if r.profit then
    local pr, pg, pb = 0.2, 1, 0.2                 -- green
    if r.profit < 0 then pr, pg, pb = 1, 0.3, 0.3 end   -- red
    tooltip:AddDoubleLine(string.format("  Profit after %d%% AH cut", floor(r.cut * 100 + 0.5)), ns.Money(r.profit),
      1, 1, 1, pr, pg, pb)
  elseif r.output then
    tooltip:AddDoubleLine("  Profit", r.missing > 0 and "reagents unpriced" or "no AH price for the result",
      1, 1, 1, GREY, GREY, GREY)
  end
end

-- What the AH price block would show for this item, or nil when there is nothing.
local function PriceFacts(P, id, link, info)
  local f = {}
  f.m, f.units, f.at, f.src, f.session = ns.CurrentLowest(id)
  if P then
    local _, typical, _, known = ns.ItemPrices(P, id)
    f.typical, f.known = typical, known
    f.vendor = ns.VendorPrice(P, id)
  end
  local suffix = link and ns.LinkSuffix(link) or 0
  if suffix ~= 0 then
    f.sm, f.sn, f.sat, f.ssrc, f.ssession = ns.CurrentLowest(id, suffix)
  end
  local recipe = RecipeOf(info)
  f.craft = recipe and ns.RecipeCost and ns.RecipeCost(recipe) or nil
  if not (f.m or f.known or f.typical or f.vendor or f.sm or f.craft) then return nil end
  return f
end

local GOOD_R, GOOD_G, GOOD_B = 0.3, 1, 0.3
-- The deposit (OBSERVED 15 Dec 2026, 542 of 545 recorded posts and a Silk Cloth test): the merchant
-- sell price x quantity x 2.5% per hour listed (2 h 5%, 8 h 20%, 24 h 60%), rounded down, at least 1c.
-- It comes back when the auction sells and is lost if it expires (observed). Best counts an 8 h post's
-- deposit as the risk of the auction not selling.
local DEPOSIT_SHARE = 0.20

-- The best way to get rid of one item: "Auction", "Disenchant" or "Vendor", and copper per item.
--   vendor  what a merchant pays (certain)
--   ah      the price you'd match on the AH, less the cut. Only counts when it beats the vendor by more
--           than the deposit you lose if it doesn't sell.
--   de      the expected value of disenchanting (assumed table), already after the cut
local function Best(vendor, ah, de, cut)
  local best, value = nil, 0
  if vendor and vendor > 0 then best, value = "Vendor", vendor end
  if ah and ah > 0 then
    local net = floor(ah * (1 - cut))
    local deposit = floor((vendor or 0) * DEPOSIT_SHARE)
    if net - deposit > (vendor or 0) and net > value then best, value = "Auction", net end
  end
  if de and de > value then best, value = "Disenchant", de end
  return best, value
end

-- The same advice for one item outside a tooltip (the Disenchant window), whatever the tooltip settings:
--   best ("Auction" | "Disenchant" | "Vendor" | nil), copper per item, the disenchant value (or nil)
-- The AH price is its own suffix's lowest ask, else the item's, else the 7-day median.
function ns.BestWay(id, link)
  id = tonumber(id)
  if not id then return nil end
  local P = ns.Prices()
  local cut = (P and tonumber(P.cut)) or 0.05
  local de = (P and ns.DisenchantValue) and ns.DisenchantValue(link or id) or nil
  local suffix = link and ns.LinkSuffix(link) or 0
  local ah = suffix ~= 0 and ns.CurrentLowest(id, suffix) or nil
  ah = ah or ns.CurrentLowest(id) or ns.Median7(id)
  local best, value = Best(ns.VendorSellPrice(id), ah, de, cut)
  return best, value, de
end

local KEEP_R, KEEP_G, KEEP_B = 1, 0.82, 0
local MAX_USE_LINES = 4

-- The verdict's reasons: at most 4 lines (the 4th says how many more), all of them while Shift is held.
-- The other account's characters (r.other, Verdict.lua) only with the setting uses_other_account on.
local function AddUseLines(tooltip, v)
  local all = v.reasons
  if type(all) ~= "table" then return end
  local others = ns.Setting ~= nil and ns.Setting("uses_other_account") == true   -- off by default
  local reasons = {}
  for _, r in ipairs(all) do
    if others or not r.other then reasons[#reasons + 1] = r end
  end
  if #reasons == 0 then return end
  local shown = #reasons
  local shift = IsShiftKeyDown and IsShiftKeyDown()
  if not shift and shown > MAX_USE_LINES then shown = MAX_USE_LINES - 1 end
  for i = 1, shown do
    local r = reasons[i]
    local cr, cg, cb = GREY, GREY, GREY
    if r.kind == "mark" and v.mark == "toss" then
      cr, cg, cb = 1, 0.4, 0.4
    elseif r.keep then
      cr, cg, cb = 0.5, 1, 0.5
    elseif r.use then
      cr, cg, cb = 1, 1, 1
    end
    tooltip:AddLine("  " .. tostring(r.text), cr, cg, cb)
  end
  if shown < #reasons then
    tooltip:AddLine(string.format("  +%d more (hold Shift)", #reasons - shown), GREY, GREY, GREY)
  end
end

-- What a merchant pays for THIS copy, as the game's own "Sell Price" line says: a damaged item sells for
-- less (the repair cost comes off), which the item's base price doesn't show. Only for single items
-- (stack size 1), where the line can't be a stack total. nil when the tooltip has no such line.
local function ShownSellPrice(data, id)
  local kind = Enum and Enum.TooltipDataLineType and Enum.TooltipDataLineType.SellPrice
  if not kind or type(data) ~= "table" or type(data.lines) ~= "table" then return nil end
  local fn = C_Item and C_Item.GetItemInfo or GetItemInfo
  local stack = fn and select(8, fn(id))
  if ns.num(stack) ~= 1 then return nil end
  for _, line in ipairs(data.lines) do
    if type(line) == "table" and line.type == kind then
      local price = ns.num(line.price)
      if price and price > 0 then return price end
    end
  end
  return nil
end

-- True when this copy can't go on the auction house: the bag slot says it is bound, or the game's own
-- tooltip carries a Soulbound / account-bound / quest item line.
local BOUND_TEXT = {}
for _, text in pairs({ ITEM_SOULBOUND, ITEM_ACCOUNTBOUND, ITEM_BNETACCOUNTBOUND, ITEM_BIND_QUEST, ITEM_CONJURED }) do
  if type(text) == "string" then BOUND_TEXT[text] = true end
end
local function IsBound(data, info)
  if info and info.getterName == "GetBagItem" and C_Container and C_Container.GetContainerItemInfo then
    local bag, slot = ns.num(info.getterArgs[1]), ns.num(info.getterArgs[2])
    local ci = bag and slot and C_Container.GetContainerItemInfo(bag, slot)
    if ci and ci.isBound then return true end
  end
  if type(data) == "table" and type(data.lines) == "table" then
    for _, line in ipairs(data.lines) do
      if type(line) == "table" and line.leftText and BOUND_TEXT[line.leftText] then return true end
    end
  end
  return false
end

local function OnItem(tooltip, data)
  if tooltip ~= GameTooltip and tooltip ~= ItemRefTooltip then return end
  if tooltip.IsForbidden and tooltip:IsForbidden() then return end
  local _, link, id = tooltip:GetItem()
  link, id = ns.str(link), ns.num(id) or ns.num(data and data.id)
  if not id then return end
  local info = TooltipInfo(tooltip)
  local P, age = ns.Prices()
  local cut = (P and tonumber(P.cut)) or 0.05

  local pr = Enabled("tooltip_prices") and PriceFacts(P, id, link, info) or nil
  local de, fig
  if P and ns.DisenchantValue and Enabled("tooltip_disenchant") then
    de = ns.DisenchantValue(link or id)
    fig = de and ns.DisenchantFigures and ns.DisenchantFigures(link or id) or nil
  end
  local vendor = ShownSellPrice(data, id) or ns.VendorSellPrice(id)
  local count = StackCount(info)

  -- The AH price this item would be posted at: its own suffix's lowest ask, else the item's, else the
  -- 7-day median when nothing is listed.
  local ah, ahText
  if pr then
    if pr.sm then
      ah = pr.sm
    elseif pr.m then
      ah = pr.m
    elseif pr.typical then
      ah, ahText = pr.typical, "median"
    end
  end
  local bound = IsBound(data, info)
  if bound then ah = nil end
  local best, value
  if Enabled("tooltip_best") then best, value = Best(vendor, ah, de, cut) end
  local verdict = (ns.Verdict and Enabled("tooltip_uses")) and ns.Verdict(id, link) or nil
  if not pr and not de and not best and not verdict and not vendor then return end

  -- Header: "Ironvault", the advice, and the prices' age only when they are getting old.
  local left = "Ironvault"
  local lr, lg, lb = LABEL_R, LABEL_G, LABEL_B
  if P and age and age >= STALE and not (pr and (pr.session or pr.ssession)) then
    -- old prices: say how old, orange from 2 h and red from a day
    left = "Ironvault (prices " .. ns.AgeText(age) .. ")"
    lr, lg, lb = AgeColour(age)
  end
  local right, rr, rg, rb
  if best then
    right = "Best: " .. best .. "  " .. ns.Money(value)
    if count > 1 and best ~= "Disenchant" then
      right = "Best: " .. best .. "  " .. ns.Money(value * count) .. " for " .. count
    end
    if best == "Auction" and ahText then right = right .. " (median)" end
    rr, rg, rb = GOOD_R, GOOD_G, GOOD_B
  end
  -- The verdict (Verdict.lua): "Keep: ..." replaces the advice when something wants the item or it is
  -- marked Keep; a Toss mark is added to the advice.
  if verdict then
    local keepLabel = ns.VerdictKeepLabel and ns.VerdictKeepLabel(verdict)
    if keepLabel then
      right, rr, rg, rb = "Keep: " .. keepLabel, KEEP_R, KEEP_G, KEEP_B
    elseif verdict.mark == "toss" then
      local toss = "|cffff6666(marked Toss)|r"
      if right then
        right = right .. "  " .. toss
      else
        right, rr, rg, rb = toss, 1, 0.4, 0.4
      end
    end
  end
  if right then
    tooltip:AddDoubleLine(left, right, lr, lg, lb, rr, rg, rb)
  else
    tooltip:AddLine(left, lr, lg, lb)
  end

  if verdict then AddUseLines(tooltip, verdict) end

  -- Three plain lines (15 Dec 2026): the lowest auction now, the disenchant estimate at the
  -- materials' lowest prices now, and what a merchant pays. Each per item.
  local ea = (count > 1) and " ea" or ""
  if bound then
    tooltip:AddDoubleLine("  Auction", "can't: soulbound", 1, 1, 1, GREY, GREY, GREY)
  elseif pr then
    if pr.sm then
      local label = pr.ssession and "  Auction, this suffix" or "  Auction, this suffix (assumed)"
      tooltip:AddDoubleLine(string.format("%s (%d listed)", label, pr.sn or 0), ns.Money(pr.sm) .. ea, 1, 1, 1, 1, 1, 1)
    elseif pr.m then
      tooltip:AddDoubleLine(string.format("  Auction (%d listed)", pr.units or 0), ns.Money(pr.m) .. ea, 1, 1, 1, 1, 1, 1)
    elseif pr.known or pr.typical then
      tooltip:AddDoubleLine("  Auction", "none listed", 1, 1, 1, GREY, GREY, GREY)
    end
  end

  if de then
    -- "Disenchant (assumed)", "(assumed, N of yours)" or "(from N of yours)": whose figures are in force.
    local label = (fig and fig.label) or "Disenchant (assumed)"
    tooltip:AddDoubleLine("  " .. label, ns.Money(de), 1, 1, 1, 1, 1, 1)
    if fig and (fig.bad or 0) > 0 then
      tooltip:AddLine(string.format("    table wrong here? %d results outside it", fig.bad), 1, 0.6, 0.2)
    end
    -- The materials and their chances only while Shift is held.
    if fig and IsShiftKeyDown and IsShiftKeyDown() then
      for _, o in ipairs(fig.outcomes) do
        local qty
        if o.min and o.max then
          qty = (o.min == o.max) and tostring(o.min) or (o.min .. "-" .. o.max)
        else
          qty = string.format("%.1f", o.avg)     -- your own average per disenchant that gave it
        end
        local pct = (o.chance == floor(o.chance)) and string.format("%d%%", o.chance) or string.format("%.1f%%", o.chance)
        tooltip:AddDoubleLine("    " .. qty .. " " .. o.name, pct, GREY, GREY, GREY, GREY, GREY, GREY)
      end
    end
  end

  if vendor then
    tooltip:AddDoubleLine("  Vendor", ns.Money(vendor) .. ea, 1, 1, 1, 1, 1, 1)
  end

  if pr and pr.craft then AddCraftLines(tooltip, pr.craft) end
end

-- A broken tooltip would fail on every hover; log the first failure only, so real errors aren't pushed out.
local failed = false
local function SafeOnItem(tooltip, data)
  local ok, err = pcall(OnItem, tooltip, data)
  if not ok and not failed then
    failed = true
    ns.LogError("tooltip", err)
  end
end

if TooltipDataProcessor and TooltipDataProcessor.AddTooltipPostCall and Enum and Enum.TooltipDataType then
  TooltipDataProcessor.AddTooltipPostCall(Enum.TooltipDataType.Item, SafeOnItem)
end

-- The game's "Sell Price" line: skipped (true = handled here) where Ironvault's own Vendor line shows it.
local function SkipSellPrice(tooltip, lineData)
  if tooltip ~= GameTooltip and tooltip ~= ItemRefTooltip then return false end
  if not Enabled("tooltip_hide_sell") then return false end
  local price = type(lineData) == "table" and ns.num(lineData.price)
  return (price and price > 0) and true or false
end

local function SafeSkipSellPrice(tooltip, lineData)
  local ok, skip = pcall(SkipSellPrice, tooltip, lineData)
  return ok and skip == true
end

if TooltipDataProcessor and TooltipDataProcessor.AddLinePreCall and Enum and Enum.TooltipDataLineType
    and Enum.TooltipDataLineType.SellPrice then
  TooltipDataProcessor.AddLinePreCall(Enum.TooltipDataLineType.SellPrice, SafeSkipSellPrice)
end
