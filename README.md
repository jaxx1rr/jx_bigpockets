# JX Big Pockets

Version 0.89 | VISE on Windows

**Stranded on a deserted island?** Press **I** and take out that sandwich you bought three days ago.

**Spotted a shipwreck?** Equip your scuba gear straight from the inventory and dive in.

**JX Big Pockets** gives you 25 inventory slots. When you bought a meal in a fast food chain just press P twice to store both items.

**Spent half an hour climbing a tower?** Save your spot before you step off the edge. Big Pockets remembers your **exact position, including height (X, Y and Z)**, so you can load back onto the platform you were standing on.

## Currently supported

- **All eight fast-food chains** including Burger Shot, Chacey's, Frank's Waffles, Hank's Waffles, Marbles, Peewees, Pollo Diablo and Taco Bomb. Pocket the food and drink from a combo separately.
- **Grocery store food** including apples, chips, chocolate and protein bars, glazed donuts, hot dogs and cheeseburgers.
- **Grocery store drinks** including water, coffee, smoothies, canned and fountain sodas, plus Lavazas, Patriot, Barracho and Pindayho beer in bottles and six-packs.
- **Street food** from Chihuahua Hotdogs.
- **Portable radio** (Portable Stereo). Pick one up in the world and press **P** to take it with you.

Look for **Put in Pocket** while holding an item. Grocery store support covers the items listed above.

## Installation

1. Close the game. Install VISE with Lua scripting, overlay support and the UI kit. This build was developed with VISE 0.9.8 and game build 1.0.2.1.
2. Open the runner directory that contains your active VISE scripts folder. Check that `scripts/lib/ui_kit.luau` is present.
3. Merge this package's `scripts` folder into that directory. Keep the filenames and the fonts subfolder intact. The script retains its original name for compatibility with existing pockets.
4. Launch the game and press **I** in free roam.

## Controls

| Key | Action |
| --- | --- |
| I | Open or close Big Pockets |
| P | Pocket the held item when the prompt appears |
| Arrow keys | Move the selection |
| Enter | Take out one item or activate the selected button |
| Q | Drop one selected item on the ground |
| Esc | Close the panel |

Pocket meal items separately. Full matching food and drink items stack up to 32. Started items use separate slots. Save and load positions on foot.

## Known limitations

- The inventory and saved position live in VISE script storage. Keep the script filename unchanged when updating.
- Ground drops are experimental. A dropped object may lose its original interactions.
- A partially used beer pack may return full after reloading. Some foods may return with a different serving count.

## Removal

Unequip scuba gear first. Close the game and remove only the three files supplied under `scripts`. Keep your VISE storage file if you want to retain your inventory.

## Credits

Scuba outfit routines adapted from [Scuba Anywhere by nilszh](https://github.com/nilszh/scuba-anywhere/tree/3d8cce2092f22af157dc05b73d435583510b9cdb). The original MIT notice is preserved in the script.

[Lato Regular](https://github.com/google/fonts/tree/main/ofl/lato) is included unmodified under the SIL Open Font License 1.1. See `scripts/fonts/JX_Lato-OFL.txt`.
