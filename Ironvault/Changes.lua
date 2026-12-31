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
  {version = "2.13.0", date = "2026-12-31", lines = {
    "Make room: a new, simpler window. One list, grouped by why each item can go, with one button per row: Sell at a merchant, Delete elsewhere. Deleting still asks you to confirm.",
    "Make room: a sort menu at the top (most useful, lowest value, highest value or name). Click a group's heading to fold it.",
    "Make room: right-click an item to mark it Keep or Toss. Items you keep are under Kept at the bottom, where Unmark removes the mark.",
  }},
  {version = "2.12.0", date = "2026-12-30", lines = {
    "Settings: a new Read item details button reads the game's tooltips for loot that Blizzard's website has no details of. Log out or /reload afterwards and Ironvault's page can show its stats. Nothing runs until you click it.",
    "Ironvault's page: every boss now has tips for tank, melee, ranged and healer. Pick your role above the boss list.",
    "Ironvault's page: better maps for the new dungeons and raids.",
    "This update adds a file: restart WoW (a /reload isn't enough).",
  }},
  {version = "2.11.0", date = "2026-12-29", lines = {
    "Ironvault's page: every dungeon now has a map with the way to each boss, including the new ones.",
    "Ironvault's page: dungeon quests are shown as whole chains, from the first step, with the one to do next.",
    "Nothing changes in the game with this update.",
  }},
  {version = "2.10.0", date = "2026-12-29", lines = {
    "Ironvault's page: each dungeon now has a guide, with the way to the entrance, where to pick up its quests, and a map, tips and loot for every boss.",
    "Ironvault's page: the world map can show just the quest givers for one dungeon.",
    "Ironvault's page: tabs open faster, and a bar shows progress when something takes a moment.",
    "Nothing changes in the game with this update.",
  }},
  {version = "2.9.0", date = "2026-12-29", lines = {
    "Merchants: shift-click an item to type how many to buy, then press Enter. Shift-click + or click Max for the most you can buy at once. It shows the total cost, and has a switch in the settings under Merchants.",
    "This update adds a file: restart WoW (a /reload isn't enough).",
  }},
  {version = "2.8.1", date = "2026-12-28", lines = {
    "Sell tab: quest items the auction house accepts, like the Green Hills of Stranglethorn pages, now show in the list.",
  }},
  {version = "2.8.0", date = "2026-12-28", lines = {
    "Quest items: the tooltip now also knows quests you haven't picked up yet, and says which of your other characters still needs an item this one is finished with.",
    "Cloth, bars and other ordinary materials are only kept for a quest while that quest is in your log.",
    "Items for quests, like the Green Hills of Stranglethorn pages, are no longer called junk by mistake.",
    "Log in once on each character so the addon knows which quests they've finished.",
    "Ironvault's page has a new Quests tab: what every quest gives and what it asks for.",
  }},
  {version = "2.7.0", date = "2026-12-27", lines = {
    "The addon now saves which of your items are for quests, worth keeping or junk, so Ironvault on the PC never suggests selling something a quest still needs.",
    "Nothing looks different in the game with this update.",
  }},
  {version = "2.6.1", date = "2026-12-27", lines = {
    "Ironvault on your PC: click the icon by the clock once to open Ironvault. No need to right-click any more.",
    "Ironvault on your PC: a new icon, a vault door.",
    "Nothing changes in the game with this update.",
  }},
  {version = "2.6.0", date = "2026-12-22", lines = {
    "Mail: the To: box suggests only your own characters (both accounts) and people you have mailed. You can still type any name.",
    "When you learn a higher rank of a spell, it replaces your previous highest rank on your action bars, out of combat. Lower ranks you keep on purpose and macros stay.",
    "Both have a switch in the settings under Mail and spells. The settings page now scrolls.",
    "This update adds files: restart WoW (a /reload isn't enough).",
  }},
}
