# Ironvault (World of Warcraft addon)

Ironvault is an addon for World of Warcraft: Forever. It records your own characters' money, items,
professions, trades and dungeon runs; shows prices on item tooltips and in the profession window; and adds
Sell and Shop tabs to the auction house. It acts only when you click: one click, one action. It never plays,
buys or sells for you.

The addon works together with a private desktop tool that is not published. This folder is published so that
anyone can read the addon's code, as Blizzard's UI Add-On Development Policy asks. The files `Prices.lua`,
`History.lua`, `Lists.lua` and `Uses.lua` are empty placeholders here: the desktop tool writes them on the
player's own PC.

Ironvault is free. It has no ads and asks for no donations.

Prices come from Blizzard's World of Warcraft Game Data API (© Blizzard Entertainment).

Not affiliated with or endorsed by Blizzard Entertainment. World of Warcraft and Blizzard Entertainment are
trademarks or registered trademarks of Blizzard Entertainment, Inc.

## Third-party libraries

- `Ironvault/Libs/LibStub`: LibStub, placed in the public domain by its authors (see the header of
  `LibStub.lua`).
- `Ironvault/Libs/LibAHTab`: LibAHTab, MIT License (see `Ironvault/Libs/LibAHTab/LICENSE`).

## Licence

Ironvault's own code is under the MIT License (see `LICENSE`).
