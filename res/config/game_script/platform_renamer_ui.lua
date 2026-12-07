--[[
Game-script descriptor - GUI half of Platform Renamer.

TPF2 runs this one in the GUI Lua state; only `guiUpdate` is used here, and it is the only hook
where `api.gui` and `game.interface` exist (see the "Lua states" topic in the official docs).

Renaming or moving this resource drops the UI's own save slot. The UI stores nothing worth
keeping - only the last names it received - but do not move it anyway, to keep both script
identities stable.
]]
function data()
    return require "platform_renamer_ui"
end
