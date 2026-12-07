--[[
mod.lua - Platform Renamer for Transport Fever 2.

TPF2 names the *station* and numbers its platforms; an individual platform has no name of its own.
This mod adds them: keyed by station group + station + terminal (the engine's own 0-based pair),
persisted with the savegame, and published so other mods can read them (event
`PlatformRenamer/PlatformNames`). Trains and ships only.

Where the names show:
  * the station window's Terminaux tab - click a platform number to rename it ("3 · Voie C");
  * the platform signs of the station - the construction is rebuilt with the names as a param;
  * the line manager - the platform picker of each stop shows the name.
The open list of that picker and the 3D labels over the platforms are drawn by the engine and keep
their numbers.

Files:
    res/config/game_script/platform_renamer.lua     engine half (game script): stores, saves, publishes
    res/config/game_script/platform_renamer_ui.lua  GUI half (game script)
    res/scripts/platform_renamer.lua                the engine module
    res/scripts/platform_renamer_ui.lua             the GUI module (Terminaux tab, line manager)
    res/scripts/platform_renamer_signs.lua          the names on the platform signs
    res/scripts/platform_renamer_strings.lua        translations for the mod's own scripts
                                                    (identical to strings.lua)
    tests/                                          offline suites: `lua tests/<name>.lua`
]]

function data()
    return {
        info = {
            minorVersion = 0,
            severityAdd = "NONE",
            severityRemove = "NONE",
            name = "Platform Renamer",
            description = _("PLATFORM_RENAMER_DESC"),
            authors = {
                {
                    name = "Kalemillion",
                    role = "CREATOR",
                },
            },
        },
        runFn = function(settings)
            -- The names on the platform signs: wraps every rail and harbour station construction
            -- (res/scripts/platform_renamer_signs.lua).
            addModifier("loadConstruction", require("platform_renamer_signs").onLoadConstruction)
        end,
    }
end
