# Platform Renamer

A Transport Fever 2 mod that gives each **platform** of a station its own name: "Voie A", "1bis",
"RER"… instead of only "1, 2, 3". Trains and ships only.

The names are saved with your game and shown in three places:

| Where | What you see |
|---|---|
| Station window, **Terminals** tab | `3 · Voie C` in the platform column. Click a number to rename. |
| The station's **platform signs** | The name instead of the digit. |
| **Line manager**, platform picker of each stop | The name instead of the digit. |

## How to use it

1. Open a train or ship station and go to the **Terminals** tab.
2. Click a platform number. The bar above the table reads "Platform 3:" and the field takes the
   current name.
3. Type the name and press **Enter**. **Escape** cancels, and an **empty** field removes the name.

If saving the name takes more than half a second, the bar shows "Renaming Platform 3…" until the
game confirms it.

**Names are 6 characters at most**, so that they fit on a platform sign: "Voie A", "1TER", "Платфо",
"東京駅第一番". The field stops at the sixth character, and spaces at either end are dropped.

## What it cannot change

The game draws two things itself, and no mod can change their text:

- the **3D labels** floating over the platforms while the Terminals tab is open;
- the **open list** of the line manager's platform picker. The button shows the name; the list
  keeps "1, 2, 3, 4".

## Station mods

The signs work by rebuilding the station with the names stored in it. Every rail and harbour
station is handled:

- **Vanilla numbering**: the modular station, NL Modular Station, and the copies of it that platform
  mods ship (Pz7 JP platforms, …). The name replaces the number exactly where the game puts it.
- **Checked by hand**: MUS (Modular Universal Station), Gare Ultime, Freestyle Train Station.
- **Any other station**: best guess. The mod renames a sign only when it is a number sign and its
  text is exactly a platform's number.

If a station shows a wrong name on its signs, add its file to `EXCLUDED` in
`res/scripts/platform_renamer_signs.lua`, then send its name so it can be supported properly. If
the game refuses to rebuild a station, the mod remembers it in the save and never tries again: that
station keeps its numbers.

## Languages

The game's 13 languages: English, French, German, Spanish, Italian, Dutch, Polish, Portuguese
(Brazil), Russian, Japanese, Korean, Chinese (Simplified and Traditional). Native speakers are
welcome to suggest better wording.

## Installing and removing

- **Install:** subscribe, or put the folder in `%APPDATA%\Transport Fever 2\mods`, then enable it
  for your game. It works in an existing save.
- **Remove:** safe. The names stay in the save but nothing reads them. The signs of a station
  show numbers again the next time you rebuild it.

## For mod authors

Other mods can read the names without depending on this mod's UI. Ask once:

```lua
game.interface.sendScriptEvent("my_mod.lua", "PlatformRenamerQuery", "PlatformRenamerQuery", nil)
```

then listen in `handleEvent(src, id, name, param)`:

```lua
if id == "PlatformRenamer/PlatformNames" or name == "PlatformRenamer/PlatformNames" then
    -- param.names[tostring(stationGroup)]["station:terminal"] = "Voie A"   (0-based pair)
    -- param.numbers / param.labels / param.numberLabels: the same keys, ready-made forms
    -- param.revision grows on every change
end
```

The pair is the one a line stop carries (`line.stops[i].station`, `.terminal`). A platform with no
name is absent from all four tables. `labels` and
`numbers` can be missing where `names` exists: always fall back to `names`.

Signs: a station built with `params.platformRenamer = { ["c:t"] = "name" }` (c = station index in
the construction, t = terminal, both 0-based) shows the names. A platform module that writes
`tostring(n)` into `result.labelText` from its `addPlatformCallback` gets the name with no change.

## Development

```
res/scripts/platform_renamer.lua          engine half: stores, saves, publishes the names
res/scripts/platform_renamer_ui.lua       GUI half: Terminals tab, line manager
res/scripts/platform_renamer_signs.lua    the names on the platform signs
res/scripts/platform_renamer_strings.lua  translations used by the scripts (same as strings.lua)
tests/                                    offline suites, run from the mod folder:
                                          lua tests/numbers_check.lua (and the others)
```

## Changelog

**Next**: the 6-character limit counts characters, not bytes (accented, Cyrillic and CJK names
were cut short, sometimes inside a character); the rename field stops at 6 characters too.
Lighter sign checks: only the names are read from a station's parameters, and each station's
construction is looked up on its own instead of through the whole map.

**1.0**: first release. Platform names in the Terminals tab, on the signs and in the line
manager's pickers. All rail and harbour stations. 13 languages.

## Credits

Author: Kalemillion
Dev: Claude Opus 5.5