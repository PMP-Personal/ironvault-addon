--[[
Ironvault - Events.lua

The ledger-type events: auction house, mail, vendor, repairs, trainer and quest rewards.

Everything here is passive. The hooks are hooksecurefunc POST-hooks: they run after the game has done
what the player clicked, read the arguments and write an event. They never call anything back.
Money amounts come from the next PLAYER_MONEY change (see ns.AddPending in Core.lua).
]]

local addonName, ns = ...
ns.loaded["Events.lua"] = true

-- Everything here needs State.lua (loaded before this file). Without it (an update's file not loaded yet,
-- Core.lua's file check) the ledger events stay off until the game restarts.
if not (ns.NoteItem and ns.ContainerInfo and ns.MerchantItem and ns.ProcessMail) then return end

-- Empty tables when a namespace is missing, so ns.Hook then simply installs nothing.
local AH = C_AuctionHouse or {}
local CC = C_Container or {}

---------------------------------------------------------------------------------------------------
-- Auction house
---------------------------------------------------------------------------------------------------

local POST_MATCH_WINDOW = 20   -- seconds in which AUCTION_HOUSE_AUCTION_CREATED can complete a post
local recentPosts = {}         -- { ev =, gt = } posts still waiting for their auction id

-- The item the player picked to post: ItemLocation -> bag item info and link. Read only.
local function LocationItem(location)
  if type(location) ~= "table" or type(location.GetBagAndSlot) ~= "function" then return nil end
  local ok, bag, slot = pcall(location.GetBagAndSlot, location)
  if not ok or bag == nil or slot == nil then return nil end
  local info = ns.ContainerInfo(bag, slot)
  if not info then return nil end
  return ns.num(info.itemID), ns.str(info.hyperlink)
end

local function RecordPost(location, duration, quantity, bid, buyout)
  local id, link = LocationItem(location)
  if not id then return end
  ns.NoteItem(id, link)
  -- `unconfirmed` stays until AUCTION_HOUSE_AUCTION_CREATED completes the post (a post the player
  -- backed out of in the game's confirmation window never gets it).
  local ev = ns.Add("post", {
    id = id, link = link, count = ns.num(quantity) or 1,
    buyout = ns.num(buyout) or 0, bid = ns.num(bid) or 0,
    duration = ns.num(duration), unconfirmed = true,
  })
  ns.AddPending("post", ev, "deposit")
  recentPosts[#recentPosts + 1] = { ev = ev, gt = GetTime() }
  while #recentPosts > 20 do table.remove(recentPosts, 1) end
end

-- PostItem(item, duration, quantity, bid, buyout): amounts are per auction (one item).
ns.Hook(AH, "PostItem", function(location, duration, quantity, bid, buyout)
  RecordPost(location, duration, quantity, bid, buyout)
end)

-- PostCommodity(item, duration, quantity, unitPrice): the price is per unit, there is no bid.
ns.Hook(AH, "PostCommodity", function(location, duration, quantity, unitPrice)
  RecordPost(location, duration, quantity, 0, unitPrice)
end)

ns.On("AUCTION_HOUSE_AUCTION_CREATED", function(_, auctionID)
  auctionID = ns.num(auctionID)
  local gt = GetTime()
  while recentPosts[1] and gt - recentPosts[1].gt > POST_MATCH_WINDOW do
    table.remove(recentPosts, 1)
  end
  local p = table.remove(recentPosts, 1)
  if p and auctionID then
    p.ev.auction = auctionID
    p.ev.unconfirmed = nil
  end
end)

ns.Hook(AH, "CancelAuction", function(auctionID)
  auctionID = ns.num(auctionID)
  if not auctionID then return end
  local known = ns.owned[auctionID]   -- from the last OWNED_AUCTIONS_UPDATED
  ns.Add("cancel", {
    auction = auctionID,
    id = known and known.id or nil,
    count = known and known.count or nil,
    buyout = known and known.buyout or nil,
  })
end)

ns.Hook(AH, "PlaceBid", function(auctionID, bidAmount)
  auctionID = ns.num(auctionID)
  if not auctionID then return end
  local id, link
  if C_AuctionHouse and C_AuctionHouse.GetAuctionInfoByID then
    -- already fetched by the Blizzard UI for the auction the player is looking at
    local ok, info = pcall(C_AuctionHouse.GetAuctionInfoByID, auctionID)
    if ok and type(info) == "table" then
      link = ns.str(info.itemLink)
      id = (type(info.itemKey) == "table" and ns.num(info.itemKey.itemID)) or ns.LinkItemID(link)
    end
  end
  if id then ns.NoteItem(id, link) end
  ns.Add("bid", { auction = auctionID, amount = ns.num(bidAmount), id = id, link = link })
end)

ns.Hook(AH, "ConfirmCommoditiesPurchase", function(itemID, quantity)
  itemID = ns.num(itemID)
  if not itemID then return end
  ns.NoteItem(itemID, nil)
  local ev = ns.Add("buy_commodity", { id = itemID, count = ns.num(quantity) or 1 })
  ns.AddPending("buy_commodity", ev, "total")
end)

-- note: 0 BidPlaced, 1 AuctionRemoved, 2 AuctionWon, 3 AuctionOutbid, 4 AuctionSold, 5 AuctionExpired
ns.On("AUCTION_HOUSE_SHOW_FORMATTED_NOTIFICATION", function(_, note, text, auctionID)
  ns.Add("ah_notice", { note = ns.num(note), text = ns.str(text), auction = ns.num(auctionID) })
end)

---------------------------------------------------------------------------------------------------
-- Mail
---------------------------------------------------------------------------------------------------

-- Mail taken from the inbox. The mail is read from the inbox cache of the last MAIL_INBOX_UPDATE,
-- because by the time a hook runs the server may already be removing the contents.
local function MailTake(index, what, slotIndex)
  index = ns.num(index)
  if not index then return end
  local entry = ns.inbox[index] or ns.ReadMail(index)
  if not entry then return end

  local invoice = false
  if GetInboxInvoiceInfo then
    local ok, kind = pcall(GetInboxInvoiceInfo, index)
    invoice = ok and ns.str(kind) ~= nil
  end
  ns.ProcessMail(index, entry)   -- records the invoice / return mail if it was not seen yet

  local money = 0
  local items = {}
  if what == "money" then
    money = entry.money
  else
    if what == "all" then money = entry.money end
    for _, it in ipairs(entry.items) do
      if what == "all" or it.slot == slotIndex then
        local out = { id = it.id, count = it.count }
        if ns.LinkSuffix(it.link) ~= 0 then out.link = it.link end
        items[#items + 1] = out
      end
    end
  end
  if money == 0 and #items == 0 then return end
  ns.Add("mail_take", {
    from = entry.from, subject = entry.subject, money = money, items = items, invoice = invoice,
  })
end

ns.Hook(nil, "TakeInboxMoney", function(index) MailTake(index, "money") end)
ns.Hook(nil, "TakeInboxItem", function(index, slotIndex) MailTake(index, "item", ns.num(slotIndex)) end)
ns.Hook(nil, "AutoLootMailItem", function(index) MailTake(index, "all") end)

local lastSend   -- { ev =, gt = }

ns.Hook(nil, "SendMail", function(recipient, subject)
  local money = GetSendMailMoney and ns.num(GetSendMailMoney()) or 0
  local cod = GetSendMailCOD and ns.num(GetSendMailCOD()) or 0
  local price = GetSendMailPrice and ns.num(GetSendMailPrice()) or 0
  local items = {}
  for slot = 1, ATTACHMENTS_MAX_SEND or 12 do
    local okL, link = pcall(GetSendMailItemLink, slot)
    link = okL and ns.str(link) or nil
    if link then
      local id = ns.LinkItemID(link)
      local okI, _, _, _, count = pcall(GetSendMailItem, slot)
      if id then
        ns.NoteItem(id, link)
        local out = { id = id, count = okI and ns.num(count) or 1 }
        if ns.LinkSuffix(link) ~= 0 then out.link = link end
        items[#items + 1] = out
      end
    end
  end
  local ev = ns.Add("mail_send", {
    to = ns.str(recipient), subject = ns.str(subject), money = money, cod = cod,
    postage = math.max(0, price - money), items = items,
  })
  lastSend = { ev = ev, gt = GetTime() }
end)

ns.On("MAIL_FAILED", function()
  if lastSend and GetTime() - lastSend.gt <= 10 then lastSend.ev.failed = true end
end)

---------------------------------------------------------------------------------------------------
-- Vendor: sell, buy, buy back, repair
---------------------------------------------------------------------------------------------------

-- Right-clicking a bag item while a merchant is open sells it. The slot is read live (the sale only
-- completes on the server after this hook runs); the last bag snapshot is the fallback.
ns.Hook(CC, "UseContainerItem", function(bag, slot)
  if not ns.IsOpen("merchant") then return end
  bag, slot = ns.num(bag), ns.num(slot)
  if not bag or not slot then return end
  local id, count, link, noValue
  local info = ns.ContainerInfo(bag, slot)
  if info and ns.num(info.itemID) then
    id, count, link = ns.num(info.itemID), ns.num(info.stackCount) or 1, ns.str(info.hyperlink)
    noValue = info.hasNoValue
  else
    local cached = ns.slots[bag .. ":" .. slot]
    if cached then
      id, count, link, noValue = cached.id, cached.count, cached.link, cached.noValue
    end
  end
  if not id or noValue then return end   -- nothing there, or an item the vendor does not buy
  ns.NoteItem(id, link)
  local facts = ns.db.items[id]
  ns.Add("vendor_sell", {
    id = id, link = link, count = count or 1, price = facts and facts.sell or nil, npc = ns.npc,
  })
end)

-- BuyMerchantItem(index, quantity): the price is per stack, so the total scales with the quantity.
ns.Hook(nil, "BuyMerchantItem", function(index, quantity)
  if not ns.IsOpen("merchant") then return end
  index = ns.num(index)
  if not index then return end
  local _, price, stack, _, extended = ns.MerchantItem(index)
  local okL, link = pcall(GetMerchantItemLink, index)
  link = okL and ns.str(link) or nil
  local id = ns.LinkItemID(link)
  if not id then return end
  ns.NoteItem(id, link)
  stack = (stack and stack > 0) and stack or 1
  local count = ns.num(quantity) or stack
  local total = price and ns.round(price * count / stack) or nil
  ns.Add("vendor_buy", { id = id, count = count, price = total, npc = ns.npc, extended = extended or nil })
end)

ns.Hook(nil, "BuybackItem", function(index)
  if not ns.IsOpen("merchant") or not GetBuybackItemInfo then return end
  index = ns.num(index)
  if not index then return end
  local okI, _, _, price, quantity = pcall(GetBuybackItemInfo, index)
  local okL, link = pcall(GetBuybackItemLink, index)
  link = okL and ns.str(link) or nil
  local id = ns.LinkItemID(link)
  if not okI or not id then return end
  ns.NoteItem(id, link)
  ns.Add("buyback", { id = id, count = ns.num(quantity) or 1, price = ns.num(price), npc = ns.npc })
end)

-- RepairAllItems(guildBankRepair): `bill` is the cost the game showed; `cost` is what the money
-- change really was (guild bank repairs cost the player nothing, so they get no `cost`).
ns.Hook(nil, "RepairAllItems", function(guildBankRepair)
  if not ns.IsOpen("merchant") or not GetRepairAllCost then return end
  local ok, bill = pcall(GetRepairAllCost)
  bill = ok and ns.num(bill) or 0
  if bill <= 0 then return end
  local guild = guildBankRepair and true or false
  local ev = ns.Add("repair", { guild = guild, bill = bill })
  if not guild then ns.AddPending("repair", ev, "cost") end
end)

---------------------------------------------------------------------------------------------------
-- Trainer
---------------------------------------------------------------------------------------------------

ns.Hook(nil, "BuyTrainerService", function(index)
  if not ns.IsOpen("trainer") then return end
  index = ns.num(index)
  if not index then return end
  local s = ns.TrainerService(index)
  if not s or s.status ~= "available" then return end   -- the game refuses anything else
  local ev = ns.Add("train", { name = s.name, profession = s.group, list_cost = s.cost })
  ns.lastTrain = GetTime()
  if (s.cost or 0) > 0 then
    ns.AddPending("train", ev, "cost")
  else
    ev.cost = 0
  end
end)

---------------------------------------------------------------------------------------------------
-- Quests
---------------------------------------------------------------------------------------------------

ns.On("QUEST_TURNED_IN", function(_, questID, xp, money)
  questID = ns.num(questID)
  if not questID then return end
  local name
  if C_QuestLog and C_QuestLog.GetTitleForQuestID then
    local ok, title = pcall(C_QuestLog.GetTitleForQuestID, questID)
    name = ok and ns.str(title) or nil
  end
  -- money is negative when the quest cost the player money
  ns.Add("quest", { quest = questID, name = name, money = ns.num(money) or 0, xp = ns.num(xp) or 0 })
end)
