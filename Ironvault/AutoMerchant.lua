--[[
Ironvault - AutoMerchant.lua (2.5.0)

When a merchant opens: sells the grey (Poor quality) items in your bags and repairs your gear with your own
gold, then says what it did in one chat line. Two settings, both on at first: auto_sell_junk, auto_repair
(Settings.lua, under Merchants).

SAFETY (Blizzard's terms come first; Core.lua's rules). With RankBars.lua, the only place the addon acts
without a click on one of its own buttons. Exception decided on 16 Dec 2026 (recorded in the project rules):
  * It runs only on MERCHANT_SHOW, which the player's own click on a merchant raises. It does what
    EllesmereUI's and many other addons' automatic junk selling and repair do.
  * Sells only Poor quality (grey) items a merchant buys (not hasNoValue), never one the player marked
    Keep (ns.GetMark), never a locked slot. Repairs only with the player's own money
    (RepairAllItems(false): never the guild bank), only when this merchant repairs and the money covers it.
  * Not in combat, not with an item on the cursor, and not while a mailbox, trade, bank or auction house
    window is open (a bag item use means something else there). The merchant is checked again right
    before every sale.
  * One pass when the merchant opens: nothing is queued, timed, repeated or chained to a later event.
    Anything left over (a slot the game refused) is sold the next time a merchant opens.
  * The one chat line is ns.ChatLine (Core.lua), in the player's own chat window; nothing is sent anywhere.
  * Events.lua's post-hooks record each sale and the repair in the ledger as for a manual one.
]]

local _, ns = ...
ns.loaded["AutoMerchant.lua"] = true

local POOR = 0
local BLOCKING = { "mail", "trade", "bank", "auction" }

local function Setting(key)
  if type(ns.Setting) ~= "function" then return false end
  local ok, v = pcall(ns.Setting, key)
  return ok and v == true
end

local function MerchantOpen()
  return ns.IsOpen and ns.IsOpen("merchant") and true or false
end

local function Blocked()
  if InCombatLockdown and InCombatLockdown() then return true end
  if (CursorHasItem and CursorHasItem()) or (GetCursorInfo and GetCursorInfo() ~= nil) then return true end
  for _, ctx in ipairs(BLOCKING) do
    if ns.IsOpen and ns.IsOpen(ctx) then return true end
  end
  return false
end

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
  return ok and ns.num(n) or 0
end

-- The vendor price of one item (copper), or nil when the client doesn't know it yet.
local function VendorPrice(id, link)
  if ns.NoteItem then ns.NoteItem(id, link) end
  local facts = ns.db and ns.db.items and ns.db.items[id]
  return facts and ns.num(facts.sell) or nil
end

-- Sells every grey stack. Returns how many stacks were sold and what the merchant pays (nil if unknown).
local function SellJunk()
  local sold, total, known = 0, 0, true
  for _, bag in ipairs(BagIds()) do
    for slot = 1, NumSlots(bag) do
      local info = ns.ContainerInfo and ns.ContainerInfo(bag, slot)
      local id = info and ns.num(info.itemID)
      if id and ns.num(info.quality) == POOR and not info.hasNoValue and not info.isLocked
          and ns.GetMark and ns.GetMark(id) ~= "keep" then
        if not MerchantOpen() or Blocked() then return sold, known and total or nil end
        local price = VendorPrice(id, ns.str(info.hyperlink))
        C_Container.UseContainerItem(bag, slot)
        sold = sold + 1
        if price then
          total = total + price * (ns.num(info.stackCount) or 1)
        else
          known = false
        end
      end
    end
  end
  return sold, known and total or nil
end

-- Repairs with the player's own money. Returns the cost, or nil when nothing was repaired.
local function Repair()
  if not (CanMerchantRepair and GetRepairAllCost and RepairAllItems) then return nil end
  local okC, can = pcall(CanMerchantRepair)
  if not okC or not can then return nil end
  local okR, cost, needed = pcall(GetRepairAllCost)
  cost = okR and ns.num(cost) or 0
  if cost <= 0 or needed == false then return nil end
  if GetMoney and GetMoney() < cost then
    return nil, cost                         -- not enough gold: say so, repair nothing
  end
  if not MerchantOpen() or Blocked() then return nil end
  RepairAllItems(false)                      -- false: the player's own gold, never the guild bank
  return cost
end

ns.On("MERCHANT_SHOW", function()
  if not MerchantOpen() or Blocked() then return end
  local parts = {}
  if Setting("auto_sell_junk") then
    local sold, value = SellJunk()
    if sold > 0 then
      parts[#parts + 1] = ("sold %d grey item%s"):format(sold, sold == 1 and "" or "s")
        .. (value and value > 0 and (" for " .. ns.Money(value)) or "")
    end
  end
  if Setting("auto_repair") then
    local cost, short = Repair()
    if cost then
      parts[#parts + 1] = "repaired for " .. ns.Money(cost)
    elseif short then
      parts[#parts + 1] = "not repaired: it costs " .. ns.Money(short) .. ", more than you carry"
    end
  end
  if #parts > 0 and ns.ChatLine then
    ns.ChatLine("Ironvault: " .. table.concat(parts, "; ") .. ".")
  end
end)
