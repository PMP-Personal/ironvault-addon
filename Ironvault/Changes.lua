--[[
Ironvault - Changes.lua (2.4.0)

What changed in each release, newest first, in plain words for the player. The settings panel shows the
newest entry. Shipped with each release (a release command regenerates it); it is not a generated data
file, and it holds no game or market data.

Each entry holds a version, a date and a list of lines.

SAFETY: data only, within the rules in Core.lua.
]]

local _, ns = ...
ns.loaded["Changes.lua"] = true

ns.CHANGES = {
  {version = "2.5.0", date = "2026-12-16", lines = {
    "When you open a merchant, Ironvault sells your grey items and repairs your gear with your own gold, then says what it did in chat. Items you marked Keep are never sold. Switch either off in the settings under Merchants.",
    "Quest items: the tooltip now says whether the QuestieDB addon is missing or too old, instead of only that the quest isn't known.",
    "This update adds a file: restart WoW (a /reload isn't enough).",
  }},
  {version = "2.4.3", date = "2026-12-16", lines = {
    "Settings: long labels no longer run into the next column.",
    "Settings: What changed now lists recent versions, not only the newest.",
  }},
  {version = "2.4.2", date = "2026-12-16", lines = {
    "Small fixes to the Ironvault app.",
  }},
  {version = "2.4.1", date = "2026-12-16", lines = {
    "The Ironvault app now follows the household server when it moves (to the Raspberry Pi), with nothing to change on your PC.",
    "First release delivered through the Ironvault app.",
  }},
  {
    version = "2.4.0",
    date = "2026-12-16",
    lines = {
      "Item uses on tooltips can also list the other account's characters. It is off at first: switch it on "
        .. "under Tooltips. Keep and Toss marks and Make room still count only your own characters.",
      "After an update that adds new files, Ironvault says \"Restart WoW to finish the Ironvault update\" in "
        .. "chat and here. Until you restart, only the new parts are switched off.",
      "Updates to Ironvault and its prices now arrive through the Ironvault app.",
      "The settings now show what changed in the latest version (this list).",
    },
  },
}
