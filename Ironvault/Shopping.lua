--[[
Ironvault - Shopping.lua

The "Ironvault Shop" tab (plan stage 4).

  Lists        Your lists live in IronvaultDB.lists ({name =, terms = {term, ...}}): create, rename, delete,
               and add, change or remove terms. Ironvault's lists come from Lists.lua (written by the
               desktop) and are read-only; they are hidden when the file was made more than 28 days ago.
               "Recent searches" (IronvaultDB.recent, newest first, at most 20) shows as a list too.
  A term       {text, exact, minLevel, maxLevel, quality (0-5), maxPrice (copper per unit), qty, itemID}.
  Search       "Search" runs the term in the editor (and remembers it under Recent searches).
               "Search list" runs every term of the selected list, one after another: each next query is
               sent when the game says the auction house is ready again (ns.AH.WhenReady, event-driven).
               "Stop" ends it. Results are combined; exact names, quality and the max price are checked
               here, on the results the game returned.
  Results      name, cheapest price per unit, units available, and (setting shop_history_columns) the
               7-day median of the hourly cheapest ask from Prices.lua (Blizzard API data) and the
               difference from it. These are asks, not sales.
  Buying       Click a result: one search for that item lists its auctions below.
                 Gear/items: click an auction, then "Buy" in the dialog (PlaceBid at the buyout).
                 Commodities: type a quantity (or click a row to take everything up to that price), click
                 "Buy"; the game prices it, a dialog shows the total, and "Buy" there confirms. The game
                 always sells the cheapest units first.
  Import/Export  Auctionator's shopping-list text ("List name^term^term", one list per line; a term is 14
               fields joined by ";"), the same format ironvault/export.py writes. Filters Ironvault does
               not use (category, item level, crafted level, minimum price, tier, expansion) are dropped
               on import, and the import says how many terms had them.
  Shift-click  With the cursor in the Name box, Shift-click an item (bags, chat link, ...): its name goes into
               the box as an exact term; Enter or Search then searches it. This is a hooksecurefunc POST-hook
               on ChatFrameUtil.InsertLink (or ChatEdit_InsertLink on clients without it). It only reads the
               link and only fills our own Name box when that has the keyboard focus; it sends no query.
               Nothing of Blizzard's is replaced or called back.

SAFETY (contract section 0): every auction house call goes through ns.AH (Actions.lua). Each search starts
from a click or the Enter key; buying needs two clicks. No OnUpdate, no timers, no chat output, no globals.
]]

local addonName, ns = ...
ns.loaded["Shopping.lua"] = true

local MAX_RECENT = 20
local MAX_AGE = 28 * 86400            -- Blizzard API data (Lists.lua) is not shown past this
local LABEL_R, LABEL_G, LABEL_B = 0.55, 0.78, 1.0
local GREY = 0.6

local floor = math.floor
local huge = math.huge
local lower = string.lower

local QUALITY_NAMES = { [0] = "Poor", "Common", "Uncommon", "Rare", "Epic", "Legendary" }
local QUALITY_OPTIONS = {
  { value = -1, text = "Any quality" },
  { value = 0, text = "Poor" },
  { value = 1, text = "Common" },
  { value = 2, text = "Uncommon" },
  { value = 3, text = "Rare" },
  { value = 4, text = "Epic" },
  { value = 5, text = "Legendary" },
}
local TIME_LEFT = { [0] = "< 30 min", "30 min - 2 h", "2 - 12 h", "12 - 48 h" }
local TERM_KEYS = { "text", "exact", "minLevel", "maxLevel", "quality", "maxPrice", "qty", "itemID" }

local ui = {}                 -- widgets, filled by Build
local editorExact = false     -- the Exact box of the term editor
local editorItemID, editorItemName   -- item id of a loaded term, kept while its name is unchanged
local run                     -- the search in progress: {terms, i, byKey, rows, hidden, failed, awaiting}
local results = {}            -- result rows shown
local detail = {}             -- {res, kind, rows, awaiting}: the clicked result and its auctions
local pendingBuy              -- {itemID, qty, res} between "Buy" and the game's price
local buySent                 -- true between a buy sent from this tab and the game's answer

---------------------------------------------------------------------------------------------------
-- Text helpers
---------------------------------------------------------------------------------------------------

local function Noop() end

local function Trim(s)
  s = tostring(s or ""):gsub("^%s+", "")
  s = s:gsub("%s+$", "")
  return s
end

-- A name safe for the text format: no ; ^ " or line breaks.
local function Clean(text)
  local s = tostring(text or ""):gsub('[;%^"\r\n\t]', " ")
  s = s:gsub("%s+", " ")
  return Trim(s)
end

-- Splits on a plain separator and keeps empty fields.
local function Split(s, sep)
  local out, start = {}, 1
  while true do
    local i = string.find(s, sep, start, true)
    if not i then
      out[#out + 1] = s:sub(start)
      break
    end
    out[#out + 1] = s:sub(start, i - 1)
    start = i + #sep
  end
  return out
end

local function StripZeros(s)
  if s:find(".", 1, true) then
    s = s:gsub("0+$", "")
    s = s:gsub("%.$", "")
  end
  if s == "" then s = "0" end
  return s
end

-- Copper as the gold number Auctionator reads ("0.0059" = 59c). Nudged up a hundredth of a copper when a
-- float multiply would land below the copper value (as ironvault/export.py does).
local function GoldString(copper)
  copper = floor(copper)
  local s = StripZeros(string.format("%.4f", copper / 10000))
  if (tonumber(s) or 0) * 10000 < copper then
    s = StripZeros(string.format("%.6f", (copper + 0.01) / 10000))
  end
  return s
end

local function GoldToCopper(s)
  local g = tonumber(Trim(s))
  if not g or g <= 0 then return nil end
  return floor(g * 10000 + 0.5)
end

---------------------------------------------------------------------------------------------------
-- Items
---------------------------------------------------------------------------------------------------

local function ItemName(id)
  if C_Item and C_Item.GetItemNameByID then return ns.str(C_Item.GetItemNameByID(id)) end
  return nil
end

local function ItemQuality(id)
  if C_Item and C_Item.GetItemQualityByID then return ns.num(C_Item.GetItemQualityByID(id)) end
  return nil
end

local function ItemLink(id)
  local get = (C_Item and C_Item.GetItemInfo) or GetItemInfo
  if not get then return nil end
  local ok, _, link = pcall(get, id)
  if ok then return ns.str(link) end
  return nil
end

local function ItemIcon(id)
  if C_Item and C_Item.GetItemIconByID then return C_Item.GetItemIconByID(id) end
  return nil
end

local function QualityColour(id)
  local q = ItemQuality(id)
  local c = q and ITEM_QUALITY_COLORS and ITEM_QUALITY_COLORS[q]
  if c then return c.r, c.g, c.b end
  return 1, 1, 1
end

local function LinkName(link)
  local get = (C_Item and C_Item.GetItemInfo) or GetItemInfo
  if get then
    local ok, name = pcall(get, link)
    if ok and ns.str(name) then return name end
  end
  return link:match("|h%[(.-)%]|h")
end

---------------------------------------------------------------------------------------------------
-- Terms
---------------------------------------------------------------------------------------------------

local function TermName(t)
  local text = ns.str(t.text)
  if text then return text end
  local id = tonumber(t.itemID)
  return (id and ItemName(id)) or (id and ("item " .. id)) or ""
end

local function CopyTerm(t)
  local c = {}
  for _, k in ipairs(TERM_KEYS) do c[k] = t[k] end
  c.exact = t.exact and true or false
  return c
end

local function SameTerm(a, b)
  for _, k in ipairs(TERM_KEYS) do
    local x, y = a[k], b[k]
    if k == "text" then
      x, y = lower(x or ""), lower(y or "")
    elseif k == "exact" then
      x, y = x and true or false, y and true or false
    end
    if x ~= y then return false end
  end
  return true
end

local function TermSummary(t)
  local s = TermName(t)
  if t.exact then s = '"' .. s .. '"' end
  local extra = {}
  if t.minLevel or t.maxLevel then extra[#extra + 1] = "lvl " .. (t.minLevel or "") .. "-" .. (t.maxLevel or "") end
  if t.quality then extra[#extra + 1] = QUALITY_NAMES[t.quality] or ("quality " .. t.quality) end
  if t.maxPrice then extra[#extra + 1] = "max " .. ns.Money(t.maxPrice) end
  if t.qty then extra[#extra + 1] = "x" .. t.qty end
  if #extra > 0 then s = s .. "  (" .. table.concat(extra, ", ") .. ")" end
  return s
end

---------------------------------------------------------------------------------------------------
-- Auctionator's shopping-list text format (see ironvault/export.py)
--   list:  name^term^term          (one list per line)
--   term:  query;category;minItemLevel;maxItemLevel;minLevel;maxLevel;minCraftedLevel;maxCraftedLevel;
--          minPrice;maxPrice;quality;tier;expansion;quantity
--          query in double quotes = exact; prices in gold; tier "#" when unset; empty = no filter
---------------------------------------------------------------------------------------------------

local function TermToText(t)
  local name = Clean(TermName(t))
  if name == "" then return nil end
  local f = {}
  for k = 1, 14 do f[k] = "" end
  f[1] = t.exact and ('"' .. name .. '"') or name
  if t.minLevel then f[5] = tostring(t.minLevel) end
  if t.maxLevel then f[6] = tostring(t.maxLevel) end
  if t.maxPrice and t.maxPrice > 0 then f[10] = GoldString(t.maxPrice) end
  if t.quality then f[11] = tostring(t.quality) end
  f[12] = "#"
  if t.qty and t.qty > 0 then f[14] = tostring(t.qty) end
  return table.concat(f, ";")
end

-- One line for a list, or nil when it has no usable term (Auctionator ignores those).
local function ListToText(list)
  local parts = { Clean(list.name) }
  if parts[1] == "" then parts[1] = "Ironvault" end
  for _, t in ipairs(list.terms or {}) do
    local s = TermToText(t)
    if s then parts[#parts + 1] = s end
  end
  if #parts < 2 then return nil end
  return table.concat(parts, "^")
end

-- term or nil (no name), and whether it had filters Ironvault drops.
local function ParseTerm(s)
  local f = Split(s, ";")
  local q = Trim(f[1])
  local inner = q:match('^"(.*)"$')
  local t = { text = Clean(inner or q), exact = inner ~= nil }
  local function Positive(k)
    local v = tonumber(Trim(f[k]))
    if v and v > 0 then return floor(v) end
    return nil
  end
  t.minLevel = Positive(5)
  t.maxLevel = Positive(6)
  t.maxPrice = GoldToCopper(f[10])
  local qv = tonumber(Trim(f[11]))
  if qv and qv >= 0 and qv <= 7 then t.quality = floor(qv) end
  t.qty = Positive(14)
  local ignored = false
  for _, k in ipairs({ 2, 3, 4, 7, 8, 9, 13 }) do
    local x = Trim(f[k])
    if x ~= "" and tonumber(x) ~= 0 then ignored = true end
  end
  local tier = Trim(f[12])
  if tier ~= "" and tier ~= "#" then ignored = true end
  if t.text == "" then return nil, ignored end
  return t, ignored
end

-- -> lists ({name, terms}), stats {terms, skipped, ignored}
local function ParseImport(text)
  text = tostring(text or ""):gsub("\r\n", "\n")
  text = text:gsub("\r", "\n")
  local lists, stats = {}, { terms = 0, skipped = 0, ignored = 0 }
  local function AddTerm(list, raw)
    raw = Trim(raw)
    if raw == "" then return end
    local t, ignored = ParseTerm(raw)
    if ignored then stats.ignored = stats.ignored + 1 end
    if t then
      list.terms[#list.terms + 1] = t
      stats.terms = stats.terms + 1
    else
      stats.skipped = stats.skipped + 1
    end
  end
  if text:find("^", 1, true) then
    for _, line in ipairs(Split(text, "\n")) do
      line = Trim(line)
      if line ~= "" then
        local parts = Split(line, "^")
        local list = { name = Clean(parts[1]), terms = {} }
        if list.name == "" then list.name = "Imported" end
        for k = 2, #parts do AddTerm(list, parts[k]) end
        lists[#lists + 1] = list
      end
    end
  else
    -- Auctionator's older text: "**List name" on a line, then one term per line.
    local list
    for _, line in ipairs(Split(text, "\n")) do
      line = Trim(line)
      if line:sub(1, 1) == "*" then
        list = { name = Clean((line:gsub("^%*+", ""))), terms = {} }
        if list.name == "" then list.name = "Imported" end
        lists[#lists + 1] = list
      elseif line ~= "" then
        if not list then
          list = { name = "Imported", terms = {} }
          lists[#lists + 1] = list
        end
        AddTerm(list, line)
      end
    end
  end
  local kept = {}
  for _, l in ipairs(lists) do
    if #l.terms > 0 then kept[#kept + 1] = l end
  end
  return kept, stats
end

---------------------------------------------------------------------------------------------------
-- Saved data
---------------------------------------------------------------------------------------------------

-- Your lists; entries that aren't {name = string, terms = table} are dropped or repaired.
local function OwnLists()
  local db = ns.db
  if type(db.lists) ~= "table" then db.lists = {} end
  local lists = db.lists
  for i = #lists, 1, -1 do
    local l = lists[i]
    if type(l) ~= "table" or type(l.name) ~= "string" then
      table.remove(lists, i)
    elseif type(l.terms) ~= "table" then
      l.terms = {}
    end
  end
  return lists
end

local function Recent()
  local db = ns.db
  if type(db.recent) ~= "table" then db.recent = {} end
  return db.recent
end

local function UIState()
  local db = ns.db
  if type(db.ui) ~= "table" then db.ui = {} end
  if type(db.ui.shop) ~= "table" then db.ui.shop = {} end
  return db.ui.shop
end

local function FindList(name)
  for i, l in ipairs(OwnLists()) do
    if l.name == name then return l, i end
  end
  return nil
end

local function UniqueName(name)
  if not FindList(name) then return name end
  local n = 2
  while FindList(name .. " (" .. n .. ")") do n = n + 1 end
  return name .. " (" .. n .. ")"
end

local function AddRecent(t)
  local list = Recent()
  local copy = CopyTerm(t)
  for i = #list, 1, -1 do
    if type(list[i]) ~= "table" or SameTerm(list[i], copy) then table.remove(list, i) end
  end
  table.insert(list, 1, copy)
  while #list > MAX_RECENT do table.remove(list) end
end

-- Ironvault's lists from Lists.lua, or an empty table when there are none or the file is too old.
function ns.IronvaultLists()
  local L = ns.ironvaultLists
  if type(L) ~= "table" or type(L.lists) ~= "table" then return {} end
  local made = tonumber(L.made)
  if not made or ns.now() - made > MAX_AGE then return {} end
  local out = {}
  for _, l in ipairs(L.lists) do
    if type(l) == "table" and type(l.name) == "string" and type(l.terms) == "table" then out[#out + 1] = l end
  end
  return out
end

-- The selected list, and whether it is read-only. kind: "own" (default), "iv" (Ironvault's) or "recent".
local function CurrentList()
  local st = UIState()
  if st.kind == "recent" then return { name = "Recent searches", terms = Recent() }, true, "recent" end
  if st.kind == "iv" then
    for _, l in ipairs(ns.IronvaultLists()) do
      if l.name == st.list then return l, true, "iv" end
    end
    return nil, true, "iv"
  end
  return FindList(st.list), false, "own"
end

---------------------------------------------------------------------------------------------------
-- Status lines and buttons
---------------------------------------------------------------------------------------------------

local function SetStatus(text)
  if ui.status then ui.status:SetText(text or "") end
end

local function DetailStatus(text)
  if ui.detailStatus then ui.detailStatus:SetText(text or "") end
end

local function SetEnabled(button, on)
  if button and button.SetEnabled then button:SetEnabled(on and true or false) end
end

local function UpdateButtons()
  local list, readOnly, kind = CurrentList()
  local hasTerms = list and list.terms and #list.terms > 0
  SetEnabled(ui.searchListBtn, hasTerms and not run)
  SetEnabled(ui.stopBtn, run ~= nil)
  SetEnabled(ui.renameBtn, kind == "own" and list ~= nil)
  SetEnabled(ui.deleteBtn, kind == "own" and list ~= nil)
  SetEnabled(ui.addTermBtn, kind == "own" and list ~= nil)
  SetEnabled(ui.saveTermBtn, kind == "own" and list ~= nil and ui.termIndex ~= nil)
  SetEnabled(ui.removeTermBtn, (kind == "own" or kind == "recent") and list ~= nil and ui.termIndex ~= nil)
  local commodity = detail.res ~= nil and detail.kind == "commodity"
  SetEnabled(ui.buyBtn, commodity)
  if ui.buyQty then ui.buyQty:SetShown(commodity) end
  if ui.buyQtyLabel then ui.buyQtyLabel:SetShown(commodity) end
  if ui.buyBtn then ui.buyBtn:SetShown(commodity) end
end

---------------------------------------------------------------------------------------------------
-- The term editor
---------------------------------------------------------------------------------------------------

local function PositiveOf(edit)
  local v = tonumber(Trim(edit:GetText()))
  if v and v > 0 then return floor(v) end
  return nil
end

local function ReadEditor()
  local text = Clean(ui.name:GetText())
  if text == "" then return nil, "Type an item name first." end
  local t = { text = text, exact = editorExact and true or false }
  t.minLevel = PositiveOf(ui.minLevel)
  t.maxLevel = PositiveOf(ui.maxLevel)
  t.qty = PositiveOf(ui.qty)
  local q = ui.quality:GetValue()
  if type(q) == "number" and q >= 0 then t.quality = q end
  local p = ui.price:GetValue()
  if type(p) == "number" and p > 0 then t.maxPrice = floor(p) end
  if editorItemID and editorItemName and lower(editorItemName) == lower(text) then t.itemID = editorItemID end
  return t
end

local function WriteEditor(t)
  local name = TermName(t)
  ui.name:SetText(name)
  editorExact = t.exact and true or false
  ui.exact:SetChecked(editorExact)
  ui.minLevel:SetText(t.minLevel and tostring(t.minLevel) or "")
  ui.maxLevel:SetText(t.maxLevel and tostring(t.maxLevel) or "")
  ui.qty:SetText(t.qty and tostring(t.qty) or "")
  ui.quality:SetValue(t.quality or -1)
  ui.price:SetValue(t.maxPrice)
  editorItemID = tonumber(t.itemID)
  editorItemName = name
end

---------------------------------------------------------------------------------------------------
-- Lists panel
---------------------------------------------------------------------------------------------------

local function ListRows()
  local rows = {}
  for _, l in ipairs(OwnLists()) do
    rows[#rows + 1] = { kind = "own", name = l.name, label = string.format("%s (%d)", l.name, #l.terms) }
  end
  for _, l in ipairs(ns.IronvaultLists()) do
    rows[#rows + 1] = { kind = "iv", name = l.name, label = string.format("%s (%d)", l.name, #l.terms) }
  end
  rows[#rows + 1] = { kind = "recent", name = "Recent searches",
                      label = string.format("Recent searches (%d)", #Recent()) }
  return rows
end

local function RefreshTerms()
  local list = CurrentList()
  local rows = {}
  if list then
    for i, t in ipairs(list.terms) do
      if type(t) == "table" then rows[#rows + 1] = { index = i, term = t } end
    end
  end
  if ui.termIndex and not (list and list.terms[ui.termIndex]) then ui.termIndex = nil end
  ui.terms:SetData(rows)
  UpdateButtons()
end

local function RefreshLists()
  ui.lists:SetData(ListRows())
  RefreshTerms()
end

local function SelectList(kind, name)
  local st = UIState()
  st.kind, st.list = kind, name
  ui.termIndex = nil
  ui.listName:SetText(kind == "own" and name or "")
  RefreshLists()
end

local function OnListClick(row)
  if not row then return end
  SelectList(row.kind, row.name)
end

local function OnTermClick(row)
  if not row then return end
  ui.termIndex = row.index
  WriteEditor(row.term)
  ui.terms:Refresh()
  UpdateButtons()
end

local function OnNewList()
  local name = Clean(ui.listName:GetText())
  local st = UIState()
  if name == "" or (st.kind == "own" and name == st.list) then name = "New list" end
  name = UniqueName(name)
  local lists = OwnLists()
  lists[#lists + 1] = { name = name, terms = {} }
  SelectList("own", name)
  SetStatus("Made the list " .. name .. ". Fill in the term fields above and click Add.")
end

local function OnRenameList()
  local list, readOnly = CurrentList()
  if not list or readOnly then return end
  local name = Clean(ui.listName:GetText())
  if name == "" then SetStatus("Type the new name in the box above Rename.") return end
  if name == list.name then return end
  if FindList(name) then SetStatus("You already have a list called " .. name .. ".") return end
  list.name = name
  SelectList("own", name)
end

local function OnDeleteList()
  local list, readOnly = CurrentList()
  if not list or readOnly then return end
  local name = list.name
  ui.dialog:Show(string.format("Delete your list \"%s\" and its %d terms?\nThis cannot be undone.", name, #list.terms),
    "Delete", function()
      ns.Safe("shop:delete", function()
        local _, i = FindList(name)
        if i then table.remove(OwnLists(), i) end
        SelectList("own", nil)
        SetStatus("Deleted the list " .. name .. ".")
      end)
    end, "Cancel")
end

local function OnAddTerm()
  local list, readOnly = CurrentList()
  if not list or readOnly then SetStatus("Select or make one of your own lists first.") return end
  local t, err = ReadEditor()
  if not t then SetStatus(err) return end
  list.terms[#list.terms + 1] = t
  ui.termIndex = #list.terms
  RefreshLists()
  SetStatus("Added " .. TermSummary(t) .. " to " .. list.name .. ".")
end

local function OnSaveTerm()
  local list, readOnly = CurrentList()
  if not list or readOnly or not ui.termIndex then return end
  local t, err = ReadEditor()
  if not t then SetStatus(err) return end
  list.terms[ui.termIndex] = t
  RefreshLists()
  SetStatus("Saved " .. TermSummary(t) .. ".")
end

local function OnRemoveTerm()
  local list, readOnly, kind = CurrentList()
  if not list or not ui.termIndex or (readOnly and kind ~= "recent") then return end
  table.remove(list.terms, ui.termIndex)
  ui.termIndex = nil
  RefreshLists()
end

---------------------------------------------------------------------------------------------------
-- Searching
---------------------------------------------------------------------------------------------------

local function BuildQuery(t)
  local q = { searchString = TermName(t), filters = {}, itemClassFilters = {} }
  if t.minLevel then q.minLevel = t.minLevel end
  if t.maxLevel then q.maxLevel = t.maxLevel end
  local F = Enum and Enum.AuctionHouseFilter
  if t.quality and F then
    local byQuality = { [0] = F.PoorQuality, F.CommonQuality, F.UncommonQuality, F.RareQuality, F.EpicQuality,
                        F.LegendaryQuality }
    local f = byQuality[t.quality]
    if f then q.filters[1] = f end
  end
  return q
end

local function KeyString(k, id)
  if type(k) ~= "table" then return tostring(id) end
  return table.concat({ tostring(k.itemID or id), tostring(k.itemLevel or 0), tostring(k.itemSuffix or 0),
                        tostring(k.battlePetSpeciesID or 0) }, ":")
end

local function AddResult(r, term, row)
  if type(row) ~= "table" then return end
  local key = row.itemKey
  local id = ns.num(row.itemID) or (type(key) == "table" and ns.num(key.itemID)) or nil
  if not id then return end
  local wantID = tonumber(term.itemID)
  if wantID and wantID ~= id then return end
  if term.exact and not wantID then
    local name = ItemName(id)          -- unknown names are kept: the game hasn't loaded them yet
    if name and lower(name) ~= lower(TermName(term)) then return end
  end
  if term.quality then
    local q = ItemQuality(id)
    if q and q ~= term.quality then return end
  end
  local price = ns.num(row.minPrice)
  if term.maxPrice and price and price > term.maxPrice then
    r.hidden = r.hidden + 1
    return
  end
  local ks = KeyString(key, id)
  if r.byKey[ks] then return end
  local res = { itemKey = key, itemID = id, price = price, available = ns.num(row.totalQuantity) or 0,
                owner = row.containsOwner and true or false, term = term, ti = r.i }
  r.byKey[ks] = res
  r.rows[#r.rows + 1] = res
end

local function ShowResults()
  local count = {}
  for _, res in ipairs(results) do
    count[res.itemID] = (count[res.itemID] or 0) + 1
    if not res.link then res.link = ItemLink(res.itemID) end
  end
  for _, res in ipairs(results) do res.dupe = count[res.itemID] > 1 end
  table.sort(results, function(a, b)
    if a.ti ~= b.ti then return a.ti < b.ti end
    local pa, pb = a.price or huge, b.price or huge
    if pa ~= pb then return pa < pb end
    return a.itemID < b.itemID
  end)
  ui.results:SetData(results, run ~= nil and #results > 0)
end

local function DoneText(r)
  local s = string.format("%d result(s) from %d term(s)", #r.rows, #r.terms)
  if r.hidden > 0 then s = s .. string.format("; %d above the max price not shown", r.hidden) end
  if r.failed > 0 then s = s .. string.format("; %d search(es) failed", r.failed) end
  return s .. "."
end

local NextTerm
NextTerm = function(r)
  if run ~= r then return end
  r.i = r.i + 1
  if r.i > #r.terms then
    run = nil
    SetStatus(DoneText(r))
    UpdateButtons()
    return
  end
  local term = r.terms[r.i]
  SetStatus(string.format("Searching %d/%d: %s", r.i, #r.terms, TermName(term)))
  ns.AH.WhenReady(function()
    if run ~= r or r.awaiting then return end
    r.awaiting = term
    local ok, sent = pcall(ns.AH.Browse, BuildQuery(term))
    if not ok then ns.LogError("shop:browse", sent) end
    if not ok or not sent then
      r.awaiting = nil
      r.failed = r.failed + 1
      NextTerm(r)
    end
  end)
end

-- Actions.lua reports a failed browse query as an "error": count the term as failed and go on.
local function OnError(msg)
  local r = run
  if not r or not r.awaiting then return end
  if type(msg) ~= "string" or not lower(msg):find("search", 1, true) then return end
  r.awaiting = nil
  r.failed = r.failed + 1
  NextTerm(r)
end

local function StartSearch(terms)
  if not (ns.AH and ns.AH.IsOpen and ns.AH.IsOpen()) then SetStatus("Open the auction house first.") return end
  local list = {}
  for _, t in ipairs(terms) do
    if type(t) == "table" and TermName(t) ~= "" then list[#list + 1] = t end
  end
  if #list == 0 then SetStatus("Nothing to search.") return end
  run = { terms = list, i = 0, byKey = {}, rows = {}, hidden = 0, failed = 0 }
  results = run.rows
  ShowResults()
  UpdateButtons()
  NextTerm(run)
end

local function OnBrowse(rows)
  local r = run
  if not r or not r.awaiting then return end
  local term = r.awaiting
  r.awaiting = nil
  if type(rows) == "table" then
    for _, row in ipairs(rows) do AddResult(r, term, row) end
  end
  ShowResults()
  NextTerm(r)
end

local function OnSearchClick()
  local t, err = ReadEditor()
  if not t then SetStatus(err) return end
  AddRecent(t)
  if UIState().kind == "recent" then RefreshLists() else ui.lists:SetData(ListRows()) end
  StartSearch({ t })
end

local function OnSearchListClick()
  local list = CurrentList()
  if not list then return end
  StartSearch(list.terms)
end

local function OnStopClick()
  local r = run
  if not r then return end
  run = nil
  SetStatus(string.format("Stopped after %d of %d terms. %d result(s).", r.i - (r.awaiting and 1 or 0), #r.terms, #r.rows))
  UpdateButtons()
end

---------------------------------------------------------------------------------------------------
-- The clicked result: its auctions, and buying
---------------------------------------------------------------------------------------------------

local function ResultName(res)
  local name = ItemName(res.itemID) or ("item " .. res.itemID)
  local lvl = type(res.itemKey) == "table" and ns.num(res.itemKey.itemLevel) or nil
  if res.dupe and lvl and lvl > 0 then name = name .. " (ilvl " .. lvl .. ")" end
  return name
end

local function OnResultClick(res)
  if not res then return end
  detail = { res = res, rows = {} }
  pendingBuy = nil
  ui.detail:SetData(detail.rows)
  ui.results:Refresh()
  ui.detailHeader:SetText("Searching for " .. ResultName(res) .. " ...")
  DetailStatus("")
  local q = res.term and res.term.qty
  ui.buyQty:SetText(q and tostring(q) or "1")
  UpdateButtons()
  local itemKey = res.itemKey
  if type(itemKey) ~= "table" and C_AuctionHouse and C_AuctionHouse.MakeItemKey then
    itemKey = C_AuctionHouse.MakeItemKey(res.itemID)
  end
  ns.AH.WhenReady(function()
    if detail.res ~= res then return end
    detail.awaiting = true
    local ok, sent = pcall(ns.AH.SearchItem, itemKey)
    if not ok then ns.LogError("shop:searchItem", sent) end
    if not ok or not sent then
      detail.awaiting = nil
      ui.detailHeader:SetText("Could not search for " .. ResultName(res) .. ".")
    end
  end)
end

local function OnResults(itemKey, kind, rows, complete)
  local res = detail.res
  if not res or not detail.awaiting then return end
  local id = type(itemKey) == "table" and ns.num(itemKey.itemID) or ns.num(itemKey)
  if id ~= res.itemID then return end
  detail.kind = kind
  local out = {}
  for _, d in ipairs(type(rows) == "table" and rows or {}) do
    if type(d) == "table" then
      out[#out + 1] = {
        auctionID = d.auctionID, owned = d.owned and true or false, unit = ns.num(d.unit),
        buyout = ns.num(d.buyout), qty = ns.num(d.quantity) or 0, timeLeft = d.timeLeft,
        link = ns.str(d.link) or res.link,
      }
    end
  end
  detail.rows = out
  ui.detail:SetData(out)
  local units = 0
  for _, d in ipairs(out) do units = units + d.qty end
  local head = string.format("%s: %d auction(s), %d unit(s)%s", ResultName(res), #out, units,
    complete == false and " (more loading)" or "")
  ui.detailHeader:SetText(head)
  if detail.hinted then
    UpdateButtons()
    return
  end
  detail.hinted = true                 -- later refreshes (after a buy) keep the last message
  if kind == "commodity" then
    DetailStatus("Type a quantity, or click a row to take everything up to that price. The game sells the cheapest units first.")
  else
    DetailStatus("Click an auction to buy it at its buyout.")
  end
  UpdateButtons()
end

local function OnDetailClick(row)
  local res = detail.res
  if not row or not res then return end
  if detail.kind == "commodity" then
    local total = 0
    for _, d in ipairs(detail.rows) do
      if not d.owned then total = total + d.qty end
      if d == row then break end
    end
    ui.buyQty:SetText(tostring(total))
    DetailStatus(string.format("%d unit(s) up to %s each. Click Buy.", total, row.unit and ns.Money(row.unit) or "?"))
    return
  end
  if row.owned then DetailStatus("That auction is yours.") return end
  if not row.buyout or row.buyout <= 0 then DetailStatus("That auction has no buyout (bid only).") return end
  local lines = { string.format("Buy %s for %s?", ResultName(res), ns.Money(row.buyout)) }
  local maxPrice = res.term and res.term.maxPrice
  local each = row.unit or (row.qty > 0 and row.buyout / row.qty) or row.buyout
  if maxPrice and each > maxPrice then
    lines[#lines + 1] = "Above this term's max price of " .. ns.Money(maxPrice) .. " per unit."
  end
  local auctionID, buyout = row.auctionID, row.buyout
  ui.dialog:Show(table.concat(lines, "\n"), "Buy", function()
    ns.Safe("shop:buyItem", function()
      local ok, err = ns.AH.BuyItem(auctionID, buyout)
      if ok then
        buySent = true
        DetailStatus("Buyout sent: " .. ns.Money(buyout) .. ". The item comes by mail if it goes through.")
      else
        DetailStatus("Not bought: " .. tostring(err or "the game refused"))
      end
    end)
  end, "Cancel")
end

local function OnBuyClick()
  local res = detail.res
  if not res or detail.kind ~= "commodity" then return end
  local qty = PositiveOf(ui.buyQty)
  if not qty then DetailStatus("Type how many to buy.") return end
  pendingBuy = { itemID = res.itemID, qty = qty, res = res }
  DetailStatus("Asking the game for the total ...")
  local ok, err = ns.AH.StartCommodityBuy(res.itemID, qty)
  if not ok then
    pendingBuy = nil
    DetailStatus("Not started: " .. tostring(err or "the game refused"))
  end
end

local function OnCommodityPrice(unitPrice, totalPrice)
  local p = pendingBuy
  if not p then return end
  local total = ns.num(totalPrice)
  if not total then return end
  local each = total / p.qty
  local lines = {
    string.format("Buy %d x %s for %s in total (about %s each)?", p.qty, ResultName(p.res), ns.Money(total), ns.Money(each)),
    "The game sells the cheapest units first.",
  }
  local maxPrice = p.res.term and p.res.term.maxPrice
  if maxPrice and each > maxPrice then
    lines[#lines + 1] = "Above this term's max price of " .. ns.Money(maxPrice) .. " per unit."
  end
  ui.dialog:Show(table.concat(lines, "\n"), "Buy", function()
    ns.Safe("shop:confirmCommodity", function()
      if pendingBuy ~= p then return end
      pendingBuy = nil
      local ok, err = ns.AH.ConfirmCommodityBuy(p.itemID, p.qty)
      if ok then
        buySent = true
        DetailStatus(string.format("Purchase of %d sent (%s). The items come by mail.", p.qty, ns.Money(total)))
      else
        DetailStatus("Not bought: " .. tostring(err or "the game refused"))
      end
    end)
  end, "Cancel", function()
    ns.Safe("shop:cancelCommodity", function()
      if pendingBuy == p then pendingBuy = nil end
      ns.AH.CancelCommodityBuy()
      DetailStatus("Purchase cancelled.")
    end)
  end)
end

local function OnCommodityFailed(reason)
  if pendingBuy then
    pendingBuy = nil
    ui.dialog:Hide()
    DetailStatus("The game could not price that purchase. Search the item again and retry.")
  elseif buySent and reason == "failed" then
    buySent = nil
    DetailStatus("The game says the purchase failed. Nothing was bought.")
  end
end

local function OnBought()
  if not buySent then return end
  buySent = nil
  DetailStatus("The game confirmed the purchase. It comes by mail. Click the result again to see what is left.")
end

local function OnClosed()
  run = nil
  pendingBuy = nil
  buySent = nil
  detail.awaiting = nil
  if ui.dialog then ui.dialog:Hide() end
  UpdateButtons()
end

---------------------------------------------------------------------------------------------------
-- Import / export
---------------------------------------------------------------------------------------------------

local function IOStatus(text) ui.ioStatus:SetText(text or "") end

local function ShowExport(text, what)
  ui.ioBox:SetText(text)
  ui.ioBox:SetFocus()
  ui.ioBox:HighlightText()
  IOStatus(what .. " Press Ctrl+C to copy.")
end

local function OnExportList()
  local list = CurrentList()
  local text = list and ListToText(list)
  if not text then IOStatus("The selected list has no terms to export.") return end
  ShowExport(text, "Exported " .. list.name .. ".")
end

local function OnExportAll()
  local lines = {}
  for _, l in ipairs(OwnLists()) do
    local s = ListToText(l)
    if s then lines[#lines + 1] = s end
  end
  if #lines == 0 then IOStatus("None of your lists has terms to export.") return end
  ShowExport(table.concat(lines, "\n"), string.format("Exported %d list(s).", #lines))
end

local function OnImport()
  local lists, stats = ParseImport(ui.ioBox:GetText())
  if #lists == 0 then IOStatus("Nothing to import: paste Auctionator shopping-list text first.") return end
  local own = OwnLists()
  local names = {}
  for _, l in ipairs(lists) do
    l.name = UniqueName(l.name)
    own[#own + 1] = l
    names[#names + 1] = l.name
  end
  local s = string.format("Imported %d list(s) with %d term(s): %s.", #lists, stats.terms, table.concat(names, ", "))
  if stats.skipped > 0 then s = s .. string.format(" %d term(s) without a name skipped.", stats.skipped) end
  if stats.ignored > 0 then
    s = s .. string.format(" %d term(s) had filters Ironvault doesn't use (category, item level, crafted level, "
      .. "min price, tier, expansion); those filters were dropped.", stats.ignored)
  end
  IOStatus(s)
  SelectList("own", lists[1].name)
end

local function BuildImportExport(frame, x, top)
  local panel = ns.UI.Panel(frame)
  panel:SetPoint("TOPLEFT", frame, "TOPLEFT", x, top)
  panel:SetPoint("BOTTOMRIGHT", frame, "BOTTOMRIGHT", -8, 36)
  panel:SetFrameLevel(frame:GetFrameLevel() + 20)
  panel:EnableMouse(true)
  panel:Hide()
  ui.io = panel

  local help = ns.UI.Text(panel, "small")
  help:SetPoint("TOPLEFT", panel, "TOPLEFT", 10, -10)
  help:SetPoint("RIGHT", panel, "RIGHT", -10, 0)
  help:SetJustifyH("LEFT")
  help:SetText("Auctionator shopping-list text: one list per line, \"name^term^term\". Paste it here and click "
    .. "Import (Ctrl+V), or export a list and copy it (Ctrl+C).")

  -- A plain scroll frame (no Blizzard template) with a multi-line edit box; mouse wheel scrolls it.
  local scroll = CreateFrame("ScrollFrame", nil, panel)
  scroll:SetPoint("TOPLEFT", panel, "TOPLEFT", 10, -40)
  scroll:SetPoint("BOTTOMRIGHT", panel, "BOTTOMRIGHT", -10, 64)
  local box = CreateFrame("EditBox", nil, scroll)
  box:SetMultiLine(true)
  box:SetAutoFocus(false)
  box:SetMaxLetters(0)
  box:SetFontObject(ChatFontNormal or GameFontHighlightSmall)
  box:SetWidth(200)
  box:SetHeight(200)
  box:SetScript("OnEscapePressed", function(self) self:ClearFocus() end)
  scroll:SetScrollChild(box)
  scroll:SetScript("OnSizeChanged", function(self, w) if w and w > 0 then box:SetWidth(w) end end)
  scroll:EnableMouse(true)
  scroll:SetScript("OnMouseDown", function() box:SetFocus() end)
  scroll:EnableMouseWheel(true)
  scroll:SetScript("OnMouseWheel", function(self, delta)
    local range = self:GetVerticalScrollRange() or 0
    local v = (self:GetVerticalScroll() or 0) - delta * 40
    if v < 0 then v = 0 elseif v > range then v = range end
    self:SetVerticalScroll(v)
  end)
  box:SetScript("OnCursorChanged", function(self, _, y, _, h)
    local top, height = -(y or 0), scroll:GetHeight() or 0
    local cur = scroll:GetVerticalScroll() or 0
    if top < cur then
      scroll:SetVerticalScroll(top)
    elseif height > 0 and top + (h or 0) > cur + height then
      scroll:SetVerticalScroll(top + (h or 0) - height)
    end
  end)
  ui.ioBox = box

  local function Btn(text, width, fn, where)
    return ns.UI.Button(panel, text, width, function() ns.Safe(where, fn) end)
  end
  local importBtn = Btn("Import", 80, OnImport, "shop:import")
  importBtn:SetPoint("BOTTOMLEFT", panel, "BOTTOMLEFT", 10, 36)
  local exportBtn = Btn("Export list", 95, OnExportList, "shop:exportList")
  exportBtn:SetPoint("LEFT", importBtn, "RIGHT", 6, 0)
  local exportAllBtn = Btn("Export all mine", 115, OnExportAll, "shop:exportAll")
  exportAllBtn:SetPoint("LEFT", exportBtn, "RIGHT", 6, 0)
  local clearBtn = Btn("Clear", 60, function() box:SetText("") IOStatus("") end, "shop:clear")
  clearBtn:SetPoint("LEFT", exportAllBtn, "RIGHT", 6, 0)
  local closeBtn = Btn("Close", 70, function() panel:Hide() end, "shop:closeIO")
  closeBtn:SetPoint("BOTTOMRIGHT", panel, "BOTTOMRIGHT", -10, 36)

  local status = ns.UI.Text(panel, "small")
  status:SetPoint("BOTTOMLEFT", panel, "BOTTOMLEFT", 10, 8)
  status:SetPoint("RIGHT", panel, "RIGHT", -10, 0)
  status:SetJustifyH("LEFT")
  if status.SetWordWrap then status:SetWordWrap(true) end
  ui.ioStatus = status
end

---------------------------------------------------------------------------------------------------
-- Shift-click an item link into the Name box
---------------------------------------------------------------------------------------------------

local function OnInsertLink(text)
  if not (ui.name and ui.frame and ui.frame:IsVisible()) then return end
  local focus = GetCurrentKeyBoardFocus and GetCurrentKeyBoardFocus()
  if focus ~= ui.name then return end
  text = ns.str(text)
  if not text or not text:find("item:", 1, true) then return end
  local name = LinkName(text)
  name = name and Clean(name)
  if not name or name == "" then return end
  -- Only fills our box: the search itself is the player's Enter key or Search click (a query never
  -- starts from inside a hook on Blizzard's code).
  ns.Safe("shop:shiftClick", function()
    WriteEditor({ text = name, exact = true })
    SetStatus("Press Enter or click Search to search for " .. name .. ".")
  end)
end

---------------------------------------------------------------------------------------------------
-- Building the tab
---------------------------------------------------------------------------------------------------

local function HistoryOn()
  if ns.Setting then return ns.Setting("shop_history_columns") ~= false end
  return true
end

local function Median(row)
  if not ns.Median7 then return nil end
  local ok, m = pcall(ns.Median7, row.itemID)
  if ok then return ns.num(m) end
  return nil
end

local function ResultColumns(width, history)
  local cols = {
    { key = "name", title = "Item", width = 0, align = "LEFT",
      text = function(row) return ResultName(row), QualityColour(row.itemID) end,
      icon = function(row) return ItemIcon(row.itemID) end },
    { key = "price", title = "Cheapest each", width = 105, align = "RIGHT",
      text = function(row) return row.price and ns.Money(row.price) or "-" end },
    { key = "available", title = "Available", width = 70, align = "RIGHT",
      text = function(row) return tostring(row.available or 0) end },
  }
  if history then
    cols[#cols + 1] = { key = "median", title = "7-day median", width = 100, align = "RIGHT",
      text = function(row)
        local m = Median(row)
        if not m then return "-", GREY, GREY, GREY end
        return ns.Money(m), GREY + 0.2, GREY + 0.2, GREY + 0.2
      end }
    cols[#cols + 1] = { key = "vs", title = "vs median", width = 70, align = "RIGHT",
      text = function(row)
        local m = Median(row)
        if not m or m <= 0 or not row.price then return "", 1, 1, 1 end
        local pct = floor((row.price - m) / m * 100 + 0.5)
        if pct < 0 then return string.format("%d%%", pct), 0.2, 1, 0.2 end
        if pct > 0 then return string.format("+%d%%", pct), 1, 0.4, 0.4 end
        return "0%", 1, 1, 1
      end }
  end
  local used = 0
  for k = 2, #cols do used = used + cols[k].width end
  cols[1].width = width - used - 24
  return cols
end

local function ShowResultList()
  local on = HistoryOn()
  ui.results = on and ui.resultsHist or ui.resultsPlain
  ui.resultsHist.frame:SetShown(on)
  ui.resultsPlain.frame:SetShown(not on)
  ui.results:SetHighlight(function(row) return row == detail.res end)
  ui.results:SetData(results)
end

local function Build(frame)
  ui.frame = frame
  -- The tab frame may not be laid out yet (it is built hidden): fall back to the AH frame's width.
  local W = frame:GetWidth()
  if (not W or W < 600) and AuctionHouseFrame and AuctionHouseFrame.GetWidth then
    W = (AuctionHouseFrame:GetWidth() or 0) - 8
  end
  if not W or W < 600 then W = 792 end
  local LEFT_W = 210
  local RIGHT_X = 8 + LEFT_W + 10
  local RIGHT_W = W - RIGHT_X - 8
  local TOP = -72                       -- below the two editor rows

  local function Click(where, fn)
    return function(...)
      local args = { ... }
      ns.Safe(where, function() fn(unpack(args)) end)
    end
  end
  local function Label(text, anchor, relTo, relPoint, x, y)
    local t = ns.UI.Text(frame, "normal")
    t:SetText(text)
    t:SetPoint(anchor, relTo, relPoint, x, y)
    return t
  end

  -- Row 1: name, exact, search buttons ------------------------------------------------------------
  local nameLabel = Label("Name", "TOPLEFT", frame, "TOPLEFT", 10, -14)
  ui.name = ns.UI.Edit(frame, 170, Noop)
  ui.name:SetPoint("LEFT", nameLabel, "RIGHT", 10, 0)
  ui.name:HookScript("OnEnterPressed", function() ns.Safe("shop:enter", OnSearchClick) end)
  ui.exact = ns.UI.Check(frame, "Exact", function() return editorExact end,
    function(v) editorExact = v and true or false end)
  ui.exact:SetPoint("LEFT", ui.name, "RIGHT", 8, 0)
  ui.searchBtn = ns.UI.Button(frame, "Search", 70, Click("shop:search", OnSearchClick))
  ui.searchBtn:SetPoint("LEFT", ui.exact, "RIGHT", 52, 0)
  ui.searchListBtn = ns.UI.Button(frame, "Search list", 90, Click("shop:searchList", OnSearchListClick))
  ui.searchListBtn:SetPoint("LEFT", ui.searchBtn, "RIGHT", 4, 0)
  ui.stopBtn = ns.UI.Button(frame, "Stop", 55, Click("shop:stop", OnStopClick))
  ui.stopBtn:SetPoint("LEFT", ui.searchListBtn, "RIGHT", 4, 0)
  ui.ioBtn = ns.UI.Button(frame, "Import/Export", 105, Click("shop:io", function()
    ui.io:SetShown(not ui.io:IsShown())
  end))
  ui.ioBtn:SetPoint("LEFT", ui.stopBtn, "RIGHT", 12, 0)

  -- Row 2: filters --------------------------------------------------------------------------------
  local levelLabel = Label("Level", "TOPLEFT", frame, "TOPLEFT", 10, -44)
  ui.minLevel = ns.UI.Edit(frame, 36, Noop)
  ui.minLevel:SetPoint("LEFT", levelLabel, "RIGHT", 10, 0)
  local dash = Label("-", "LEFT", ui.minLevel, "RIGHT", 4, 0)
  ui.maxLevel = ns.UI.Edit(frame, 36, Noop)
  ui.maxLevel:SetPoint("LEFT", dash, "RIGHT", 8, 0)
  ui.quality = ns.UI.Choice(frame, QUALITY_OPTIONS, Noop)
  ui.quality.frame:SetPoint("LEFT", ui.maxLevel, "RIGHT", 12, 0)
  ui.quality:SetValue(-1)
  local priceLabel = Label("Max each", "LEFT", ui.quality.frame, "RIGHT", 12, 0)
  ui.price = ns.UI.MoneyInput(frame, Noop)
  ui.price.frame:SetPoint("LEFT", priceLabel, "RIGHT", 8, 0)
  local qtyLabel = Label("Qty", "LEFT", ui.price.frame, "RIGHT", 12, 0)
  ui.qty = ns.UI.Edit(frame, 44, Noop)
  ui.qty:SetPoint("LEFT", qtyLabel, "RIGHT", 10, 0)

  -- Left column: lists and terms ------------------------------------------------------------------
  local LISTS_H = 110
  ui.lists = ns.UI.List(frame, {
    { key = "label", title = "Lists", width = LEFT_W - 4, align = "LEFT",
      text = function(row)
        if row.kind == "iv" then return row.label, LABEL_R, LABEL_G, LABEL_B end
        if row.kind == "recent" then return row.label, GREY + 0.2, GREY + 0.2, GREY + 0.2 end
        return row.label, 1, 1, 1
      end },
  }, 16, Click("shop:listClick", OnListClick))
  ui.lists.frame:SetPoint("TOPLEFT", frame, "TOPLEFT", 8, TOP)
  ui.lists.frame:SetSize(LEFT_W, LISTS_H)
  ui.lists:SetHighlight(function(row)
    local st = UIState()
    return row.kind == (st.kind or "own") and row.name == st.list
  end)

  ui.listName = ns.UI.Edit(frame, LEFT_W - 10, Noop)
  ui.listName:SetPoint("TOPLEFT", ui.lists.frame, "BOTTOMLEFT", 6, -6)
  ui.newBtn = ns.UI.Button(frame, "New", 66, Click("shop:newList", OnNewList))
  ui.newBtn:SetPoint("TOPLEFT", ui.lists.frame, "BOTTOMLEFT", 0, -32)
  ui.renameBtn = ns.UI.Button(frame, "Rename", 70, Click("shop:renameList", OnRenameList))
  ui.renameBtn:SetPoint("LEFT", ui.newBtn, "RIGHT", 2, 0)
  ui.deleteBtn = ns.UI.Button(frame, "Delete", 66, Click("shop:deleteList", OnDeleteList))
  ui.deleteBtn:SetPoint("LEFT", ui.renameBtn, "RIGHT", 2, 0)

  ui.terms = ns.UI.List(frame, {
    { key = "term", title = "Terms (click to edit)", width = LEFT_W - 4, align = "LEFT",
      text = function(row) return TermSummary(row.term), 1, 1, 1 end },
  }, 16, Click("shop:termClick", OnTermClick))
  ui.terms.frame:SetPoint("TOPLEFT", ui.lists.frame, "BOTTOMLEFT", 0, -60)
  ui.terms.frame:SetPoint("BOTTOMLEFT", frame, "BOTTOMLEFT", 8, 34)
  ui.terms.frame:SetWidth(LEFT_W)
  ui.terms:SetHighlight(function(row) return row.index == ui.termIndex end)

  ui.addTermBtn = ns.UI.Button(frame, "Add", 66, Click("shop:addTerm", OnAddTerm))
  ui.addTermBtn:SetPoint("TOPLEFT", ui.terms.frame, "BOTTOMLEFT", 0, -4)
  ui.saveTermBtn = ns.UI.Button(frame, "Save", 70, Click("shop:saveTerm", OnSaveTerm))
  ui.saveTermBtn:SetPoint("LEFT", ui.addTermBtn, "RIGHT", 2, 0)
  ui.removeTermBtn = ns.UI.Button(frame, "Remove", 66, Click("shop:removeTerm", OnRemoveTerm))
  ui.removeTermBtn:SetPoint("LEFT", ui.saveTermBtn, "RIGHT", 2, 0)

  -- Right side: results, then the clicked item's auctions ----------------------------------------
  local RESULTS_H = 150
  ui.resultsHist = ns.UI.List(frame, ResultColumns(RIGHT_W, true), 16, Click("shop:resultClick", OnResultClick))
  ui.resultsPlain = ns.UI.List(frame, ResultColumns(RIGHT_W, false), 16, Click("shop:resultClick", OnResultClick))
  for _, l in ipairs({ ui.resultsHist, ui.resultsPlain }) do
    l.frame:SetPoint("TOPLEFT", frame, "TOPLEFT", RIGHT_X, TOP)
    l.frame:SetPoint("TOPRIGHT", frame, "TOPRIGHT", -8, TOP)
    l.frame:SetHeight(RESULTS_H)
  end

  ui.detailHeader = ns.UI.Text(frame, "small")
  ui.detailHeader:SetPoint("TOPLEFT", ui.resultsHist.frame, "BOTTOMLEFT", 2, -6)
  ui.detailHeader:SetJustifyH("LEFT")
  ui.detailHeader:SetText("Click a result to list its auctions.")
  ui.credit = ns.UI.Text(frame, "small")
  ui.credit:SetTextColor(GREY, GREY, GREY)
  ui.credit:SetPoint("TOPRIGHT", ui.resultsHist.frame, "BOTTOMRIGHT", -2, -6)
  ui.credit:SetJustifyH("RIGHT")
  ui.credit:SetText("Medians and Ironvault's lists: Blizzard API data (asks, not sales)")

  ui.detail = ns.UI.List(frame, {
    { key = "unit", title = "Price each", width = 120, align = "RIGHT",
      text = function(row)
        if not row.buyout or row.buyout <= 0 then return "bid only", GREY, GREY, GREY end
        return ns.Money(row.unit or row.buyout), 1, 1, 1
      end },
    { key = "qty", title = "Quantity", width = 80, align = "RIGHT",
      text = function(row) return tostring(row.qty or 0) end },
    { key = "buyout", title = "Buyout", width = 120, align = "RIGHT",
      text = function(row) return row.buyout and ns.Money(row.buyout) or "-" end },
    { key = "time", title = "Time left", width = 90, align = "RIGHT",
      text = function(row) return TIME_LEFT[ns.num(row.timeLeft) or -1] or "", GREY + 0.2, GREY + 0.2, GREY + 0.2 end },
    { key = "note", title = "", width = RIGHT_W - 120 - 80 - 120 - 90 - 24, align = "LEFT",
      text = function(row)
        if row.owned then return "yours", LABEL_R, LABEL_G, LABEL_B end
        return ""
      end },
  }, 16, Click("shop:detailClick", OnDetailClick))
  ui.detail.frame:SetPoint("TOPLEFT", ui.resultsHist.frame, "BOTTOMLEFT", 0, -22)
  ui.detail.frame:SetPoint("BOTTOMRIGHT", frame, "BOTTOMRIGHT", -8, 66)
  ui.detail:SetHighlight(function(row) return row.owned end)

  ui.buyQtyLabel = ns.UI.Text(frame, "normal")
  ui.buyQtyLabel:SetText("Quantity")
  ui.buyQtyLabel:SetPoint("TOPLEFT", ui.detail.frame, "BOTTOMLEFT", 2, -10)
  ui.buyQty = ns.UI.Edit(frame, 60, Noop)
  ui.buyQty:SetPoint("LEFT", ui.buyQtyLabel, "RIGHT", 10, 0)
  ui.buyBtn = ns.UI.Button(frame, "Buy", 70, Click("shop:buy", OnBuyClick))
  ui.buyBtn:SetPoint("LEFT", ui.buyQty, "RIGHT", 6, 0)
  ui.detailStatus = ns.UI.Text(frame, "small")
  ui.detailStatus:SetPoint("LEFT", ui.buyBtn, "RIGHT", 8, 0)
  ui.detailStatus:SetPoint("RIGHT", frame, "RIGHT", -8, 0)
  ui.detailStatus:SetJustifyH("LEFT")
  if ui.detailStatus.SetWordWrap then ui.detailStatus:SetWordWrap(true) end

  -- Footer: status line and the full scan button ---------------------------------------------------
  local scanWidget = ns.FullScan and ns.FullScan.Button and ns.FullScan.Button(frame)
  if scanWidget then scanWidget:SetPoint("BOTTOMRIGHT", frame, "BOTTOMRIGHT", -8, 4) end
  ui.status = ns.UI.Text(frame, "small")
  ui.status:SetPoint("BOTTOMLEFT", frame, "BOTTOMLEFT", RIGHT_X, 12)
  if scanWidget then
    ui.status:SetPoint("RIGHT", scanWidget, "LEFT", -8, 0)
  else
    ui.status:SetPoint("RIGHT", frame, "RIGHT", -8, 0)
  end
  ui.status:SetJustifyH("LEFT")
  if ui.status.SetWordWrap then ui.status:SetWordWrap(true) end

  ui.dialog = ns.UI.Dialog(frame, "Ironvault Shop")
  BuildImportExport(frame, RIGHT_X, TOP)

  -- Events ----------------------------------------------------------------------------------------
  ns.AH.Subscribe("browse", function(rows) ns.Safe("shop:onBrowse", OnBrowse, rows) end)
  ns.AH.Subscribe("results", function(...) ns.Safe("shop:onResults", OnResults, ...) end)
  ns.AH.Subscribe("commodityPrice", function(...) ns.Safe("shop:onCommodityPrice", OnCommodityPrice, ...) end)
  ns.AH.Subscribe("commodityFailed", function(reason) ns.Safe("shop:onCommodityFailed", OnCommodityFailed, reason) end)
  ns.AH.Subscribe("bought", function() ns.Safe("shop:onBought", OnBought) end)
  ns.AH.Subscribe("error", function(msg) ns.Safe("shop:onError", OnError, msg) end)
  ns.AH.Subscribe("closed", function() ns.Safe("shop:onClosed", OnClosed) end)
  ns.AH.Subscribe("show", function() ns.Safe("shop:onShow", RefreshLists) end)  -- Lists.lua may have changed age
  if ns.OnSettingChanged then
    ns.OnSettingChanged("shop_history_columns", function() ns.Safe("shop:historySetting", ShowResultList) end)
  end

  -- Start-up state --------------------------------------------------------------------------------
  local st = UIState()
  if not st.kind then st.kind = "own" end
  if st.kind == "own" and not FindList(st.list) then
    local first = OwnLists()[1]
    st.list = first and first.name or nil
  end
  ui.listName:SetText(st.kind == "own" and st.list or "")
  ShowResultList()
  RefreshLists()
  ui.buyQty:SetText("1")
  SetStatus("Pick a list and click Search list, or type a name and click Search. Shift-click an item while "
    .. "the cursor is in the Name box to put its name there.")
end

---------------------------------------------------------------------------------------------------
-- Registration
---------------------------------------------------------------------------------------------------

-- Needs UI.lua and Actions.lua (both loaded before this file); without one of them the tab stays off.
if ns.Tabs and ns.Tabs.Register and ns.UI and ns.AH then
  ns.Tabs.Register({
    id = "shop",
    label = "Ironvault Shop",
    order = 2,
    enabled = function()
      if ns.Setting then return ns.Setting("shop_tab") ~= false end
      return true
    end,
    build = function(frame) ns.Safe("shop:build", Build, frame) end,
  })
end

-- Shift-click: a POST-hook (hooksecurefunc via ns.Hook) on the game's link insertion. It does nothing
-- unless our own Name box has the keyboard focus. ChatFrameUtil.InsertLink on newer clients, else the
-- older global ChatEdit_InsertLink (only one of the two, so a click is not handled twice).
if ChatFrameUtil and type(ChatFrameUtil.InsertLink) == "function" then
  ns.Hook(ChatFrameUtil, "InsertLink", OnInsertLink)
else
  ns.Hook(nil, "ChatEdit_InsertLink", OnInsertLink)
end
