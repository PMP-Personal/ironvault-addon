--[[
Ironvault - BuyAmount.lua

How many to buy from a merchant. Shift-clicking a merchant's item opens the game's small amount box, where
every click on its arrow adds one. This opens Ironvault's own box in its place: type the amount, use - and +,
shift-click + for the most you can buy at once (shift-click - for the least), or click Max. It shows what the
amount costs. Enter or Buy buys it. Setting: buy_amount.

SAFETY (Core.lua's rules): one click or Enter by the player, one purchase of at most one stack, the same call
the game's own box makes. Nothing is queued, repeated or timed, and nothing is bought without that click.
  * It only opens where the game just opened its own box for a merchant's item, with the game's own limits, and
    closes that box (Hide, nothing is written to it).
  * Items that cost something other than gold, or can't be refunded, keep the game's box and its questions.
    So does a gamepad, and so does a box in which a key is still held down.
  * The item is checked again right before buying, so a turned page never buys something else.
  * EllesmereUI's own Bulk Buy, when it is on, has already closed the game's box: this one stays away.
]]

local _, ns = ...
ns.loaded["BuyAmount.lua"] = true

local floor, min, max = math.floor, math.min, math.max

local box          -- our window, built the first time it is needed
local cur          -- { owner, index, id, step, most, price } while it is open

-- Buyable amounts are whole lots: 1, 2, 3 ... or, for arrows, 200, 400 ...
local function Lots(n)
  return min(max(floor((n or 0) / cur.step), 1) * cur.step, cur.most)
end

local function Amount()
  return ns.num(tonumber(box.edit:GetText()))
end

local function Close()
  cur = nil
  if box then box:Hide() end
end

local function ShowCost()
  local n = Amount()
  local ok = n ~= nil and n >= 1
  box.buy:SetEnabled(ok)
  if not ok then
    box.cost:SetText("")
    return
  end
  n = Lots(n)
  local text = ns.Money(ns.round(cur.price * n / cur.step))
  if n ~= Amount() then text = n .. " for " .. text end
  box.cost:SetText(text)
end

local function SetAmount(n)
  box.edit:SetText(tostring(Lots(n)))
  box.edit:HighlightText()
  ShowCost()
end

-- The merchant still shows the chosen item in the same place.
local function StillThere()
  return cur ~= nil and ns.IsOpen("merchant") and MerchantFrame.selectedTab == 1 and cur.owner:IsVisible()
      and cur.owner:GetID() == cur.index and GetMerchantItemID(cur.index) == cur.id
end

local function Buy()
  local n = cur and Amount()
  if not n or n < 1 then return end
  if not StillThere() then return Close() end
  local index, count = cur.index, Lots(n)
  Close()
  BuyMerchantItem(index, count)
end

local function Build()
  local UI = ns.UI
  local f = UI.Panel(UIParent)
  f:SetSize(212, 122)
  f:SetFrameStrata("DIALOG")
  f:SetClampedToScreen(true)
  f:EnableMouse(true)
  if f.SetBackdropColor then f:SetBackdropColor(0.05, 0.05, 0.05, 0.97) end
  f:Hide()

  f.name = UI.Text(f, "normal")
  f.name:SetPoint("TOPLEFT", f, "TOPLEFT", 12, -10)
  f.name:SetPoint("TOPRIGHT", f, "TOPRIGHT", -12, -10)
  f.name:SetWordWrap(false)

  local less = UI.Button(f, "-", 26, function()
    SetAmount(IsShiftKeyDown() and 1 or (Amount() or 0) - cur.step)
  end)
  less:SetPoint("TOPLEFT", f, "TOPLEFT", 12, -32)
  f.edit = UI.Edit(f, 56, ShowCost)
  f.edit:SetPoint("LEFT", less, "RIGHT", 10, 0)
  f.edit:SetNumeric(true)
  f.edit:SetMaxLetters(5)
  f.edit:SetJustifyH("CENTER")
  f.edit:SetScript("OnEnterPressed", function() ns.Safe("buy:enter", Buy) end)
  f.edit:SetScript("OnEscapePressed", Close)
  local more = UI.Button(f, "+", 26, function()
    SetAmount(IsShiftKeyDown() and cur.most or (Amount() or 0) + cur.step)
  end)
  more:SetPoint("LEFT", f.edit, "RIGHT", 6, 0)
  f.max = UI.Button(f, "Max", 58, function() SetAmount(cur.most) end)
  f.max:SetPoint("LEFT", more, "RIGHT", 6, 0)

  f.cost = UI.Text(f, "small")
  f.cost:SetPoint("TOPLEFT", f, "TOPLEFT", 12, -64)

  f.buy = UI.Button(f, "Buy", 90, Buy)
  f.buy:SetPoint("BOTTOMLEFT", f, "BOTTOMLEFT", 12, 10)
  local cancel = UI.Button(f, "Cancel", 90, Close)
  cancel:SetPoint("BOTTOMRIGHT", f, "BOTTOMRIGHT", -12, 10)
  return f
end

-- After the game handled a shift-click on a merchant's item: did it open its amount box on that item?
ns.Hook(nil, "MerchantItemButton_OnModifiedClick", function(button)
  local game = StackSplitFrame
  if not ns.Setting("buy_amount") or not ns.UI or not ns.IsOpen("merchant") then return end
  if not game or not game:IsShown() or game.owner ~= button or MerchantFrame.selectedTab ~= 1 then return end
  if button.extendedCost or button.showNonrefundablePrompt then return end
  if game.down and next(game.down) then return end
  if InputUtil and InputUtil.IsGamepadUIEnabled and InputUtil.IsGamepadUIEnabled() then return end
  local index = button:GetID()
  local name, price, stack, left, extended = ns.MerchantItem(index)
  local id = GetMerchantItemID(index)
  local step, most = max(stack or 1, 1), ns.num(game.maxStack)
  if not (name and price and id and most) or extended then return end
  if left and left >= 0 then most = min(most, left * step) end
  most = floor(most / step) * step
  if most < step then return end

  box = box or Build()
  game:Hide()
  cur = { owner = button, index = index, id = id, step = step, most = most, price = price }
  box.name:SetText(name)
  box.max:SetText("Max " .. most)
  box:ClearAllPoints()
  box:SetPoint("BOTTOMLEFT", button, "TOPLEFT", 0, 0)
  box:Show()
  SetAmount(step)
  box.edit:SetFocus()
end)

-- A turned page, the buyback tab or a sold-out item: the box closes rather than point at something else.
ns.Hook(nil, "MerchantFrame_Update", function()
  if cur and not StillThere() then Close() end
end)
ns.On("MERCHANT_CLOSED", Close)
