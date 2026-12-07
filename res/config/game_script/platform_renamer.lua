--[[
Game-script descriptor - ENGINE half of Platform Renamer.

Mirrors the base game's own colocated form (see res/config/game_script/arrivaltracker.lua in
the game's own res tree, which does exactly this).

NOTE: this file's resource name ("<modId>::/platform_renamer") is the identity of the game-script
entity that holds the persisted platform names. Renaming or moving it drops that entity on load
and every save loses its names - do not move it once the mod is public.
]]
function data()
    return require "platform_renamer"
end
