--[[
platform_renamer.lua - ENGINE half of Platform Renamer.

Owns the platform names and persists them with the savegame.

Runs in the ENGINE Lua state: `api.gui` and `game.interface` do NOT exist here, and the only
hook that can talk to the GUI or to other mods is a command -
`api.cmd.make.sendScriptEvent(fileName, id, name, param)`. That asymmetry is the single most
important thing to know about a TPF2 mod.

Storage
-------
    names[stationGroupEntity][ "stationIdx:terminalIdx" ] = "name"

Both indices are the ENGINE's own **0-based** ones - the station's position inside the group and
the terminal's inside the station - because that is the pair a line stop carries
(`line.stops[].station` / `.terminal`) and the pair the platform numbering walks. The compound key
is a STRING on purpose: this table makes the savegame round trip, and table keys come back as
strings.

Nothing here is a userdata: `save()` may only return nil / boolean / number / string / table, and
a userdata in there makes the serialiser throw and hard-crashes the game on the next load.
]]

local M = {}

-- The names on the platform signs (rebuilds the station constructions): platform_renamer_signs.lua
local signs = require "platform_renamer_signs"

local STATE_VERSION = 1
-- Six CHARACTERS, by design (the user, 2026-12-07): a name has to fit on a platform sign.
local MAX_NAME_LENGTH = 6

-- The mod's public event channel. Verified contract (proven in the Timetables port): an
-- emitted event carries its NAME in BOTH the id and the name slot, so a consumer's
-- `handleEvent(src, id, name, param)` can match on either.
local EVENT_NAMES = "PlatformRenamer/PlatformNames"    -- engine -> everyone: the names changed
local EDIT_CHANNEL = "PlatformRenamerEdit"             -- GUI -> engine: one name to store
local QUERY_CHANNEL = "PlatformRenamerQuery"           -- GUI -> engine: send me the names

-- `signsBlocked`: constructions whose rebuild the engine refused (conId string -> "file: reason"),
-- owned by platform_renamer_signs.lua; saved so a refused construction never asserts again.
local state = { version = STATE_VERSION, names = {}, signsBlocked = {} }
signs.setBlockedStore(state.signsBlocked)

-- Bumped on every change, so `update` can publish once per change instead of once per tick.
local revision = 0
local publishedRevision = -1

-- Diagnostics: the engine calls `load` and `save` over and over, so both log only when the amount
-- of data actually changes (see the note in `load`).
local lastLoadedCount = -1
local lastSavedCount = -1

local function keyOf(stationIdx, terminalIdx)
    return tostring(stationIdx) .. ":" .. tostring(terminalIdx)
end

--- The first `n` CHARACTERS of a UTF-8 string. Lua 5.2 has no utf8 library and `#s` counts bytes:
--- cutting at 6 bytes left 3 letters of "Платформа" or 2 of "番線名", and could split a character in
--- two (invalid UTF-8 on the sign). A character starts at every byte that is not 10xxxxxx.
local function firstChars(s, n)
    local count = 0
    for i = 1, #s do
        local b = string.byte(s, i)
        if b < 0x80 or b >= 0xC0 then
            count = count + 1
            if count > n then return string.sub(s, 1, i - 1) end
        end
    end
    return s
end

local function normName(name)
    if name == nil then return nil end
    local s = tostring(name)
    -- Trim: a trailing space is almost always a typo, and it would be invisible in the UI.
    s = s:gsub("^%s+", ""):gsub("%s+$", "")
    if s == "" then return nil end
    s = firstChars(s, MAX_NAME_LENGTH)
    return s
end

--- The stored name for one platform, or nil.
function M.nameFor(groupEntity, stationIdx, terminalIdx)
    if groupEntity == nil or stationIdx == nil or terminalIdx == nil then return nil end
    local byStation = state.names[tostring(groupEntity)]
    if byStation == nil then return nil end
    return byStation[keyOf(stationIdx, terminalIdx)]
end

--- Set (or clear, with an empty name) one platform's name. Returns true when something changed.
function M.setName(groupEntity, stationIdx, terminalIdx, name)
    if groupEntity == nil or stationIdx == nil or terminalIdx == nil then return false end

    local groupKey = tostring(groupEntity)
    local stationKey = keyOf(stationIdx, terminalIdx)
    local cleaned = normName(name)

    local byStation = state.names[groupKey]
    local before = byStation ~= nil and byStation[stationKey] or nil
    if before == cleaned then return false end

    if cleaned == nil then
        if byStation == nil then return false end
        byStation[stationKey] = nil
        -- Drop an emptied group, so the state cannot grow with every station ever touched.
        if next(byStation) == nil then state.names[groupKey] = nil end
    else
        byStation = byStation or {}
        state.names[groupKey] = byStation
        byStation[stationKey] = cleaned
    end

    revision = revision + 1
    return true
end

--- Engine "vectors" are userdata: `#` on them is unreliable, so they are copied to plain arrays.
--- Same helper as the GUI half (`platform_renamer_ui.lua`), which is proven against the live
--- components: a group's `stations` and a station's `terminals` are both read this way.
local function toArray(v)
    local out = {}
    if v == nil then return out end
    if type(v) == "table" then
        local n = 0
        for i, item in ipairs(v) do out[i] = item; n = i end
        if n > 0 then return out end
        for _, item in pairs(v) do out[#out + 1] = item end
        return out
    end
    local i = 1
    while i <= 100000 do
        local ok, item = pcall(function() return v[i] end)
        if not ok or item == nil then break end
        out[i] = item
        i = i + 1
    end
    return out
end

--- The 1-based platform number the player reads, for one (station, terminal) pair of a group.
--- The walk is the game's own numbering: a group lists its stations, each station lists its
--- terminals, and the count accumulates across the walk. This is the INVERSE of the pairing the GUI
--- derives from a row's number, so the two halves cannot disagree about which platform is which.
--- Returns nil when the entities cannot be read; the caller then publishes the name without a label.
local function flatNumber(groupEntity, stationIdx, terminalIdx)
    local okGroup, group = pcall(function()
        return api.engine.getComponent(groupEntity, api.type.ComponentType.STATION_GROUP)
    end)
    if not okGroup or group == nil then return nil end
    local seen = 0
    local idx = 0
    for _, stationEntity in ipairs(toArray(group.stations)) do
        local okStation, station = pcall(function()
            return api.engine.getComponent(stationEntity, api.type.ComponentType.STATION)
        end)
        if not okStation or station == nil then return nil end
        local count = #toArray(station.terminals)
        if idx == stationIdx then
            if terminalIdx >= 0 and terminalIdx < count then return seen + terminalIdx + 1 end
            return nil
        end
        seen = seen + count
        idx = idx + 1
    end
    return nil
end

--- Every name, as a plain copy: the UI and other mods receive this, and it must contain nothing
--- but strings and numbers.
function M.snapshot()
    local out = {}
    for groupKey, byStation in pairs(state.names) do
        local copy = {}
        for k, v in pairs(byStation) do copy[k] = v end
        out[groupKey] = copy
    end
    return out
end

--- The SAME names, prepared for display, so a consumer does not have to know how this mod numbers
--- platforms. Four views of one name, published together because they are different needs:
---
---     names         "Voie A"        the name alone - what to store, sort or compare
---     numbers       3               the 1-based platform number the player reads
---     labels        "Voie A (3)"    the name carrying its number - the usual display form
---     numberLabels  "3 (Voie A)"    the number first, for a column that already sorts or aligns on
---                                   the platform number
---
--- A platform whose group cannot be read gets `names` only: a missing entry is unknown, never a
--- silently wrong number.
function M.labels()
    local labels, numbers, numberLabels = {}, {}, {}
    for groupKey, byStation in pairs(state.names) do
        local groupEntity = tonumber(groupKey)
        local byLabel, byNumber, byNumberLabel = {}, {}, {}
        for pairKey, name in pairs(byStation) do
            local stationIdx, terminalIdx = string.match(pairKey, "^(%-?%d+):(%-?%d+)$")
            if stationIdx ~= nil then
                local n = flatNumber(groupEntity, tonumber(stationIdx), tonumber(terminalIdx))
                if n ~= nil then
                    byNumber[pairKey] = n
                    byLabel[pairKey] = tostring(name) .. " (" .. tostring(n) .. ")"
                    byNumberLabel[pairKey] = tostring(n) .. " (" .. tostring(name) .. ")"
                end
            end
        end
        if next(byLabel) ~= nil then
            labels[groupKey] = byLabel
            numbers[groupKey] = byNumber
            numberLabels[groupKey] = byNumberLabel
        end
    end
    return labels, numbers, numberLabels
end

--- How many platforms carry a name. Cheap, and useful as a log/verification line.
function M.count()
    local n = 0
    for _, byStation in pairs(state.names) do
        for _ in pairs(byStation) do n = n + 1 end
    end
    return n
end

--- Publish the names. This is a COMMAND, which is why it works from the engine state at all -
--- `game.interface.sendScriptEvent` exists only in `guiUpdate`. Shape copied from the verified
--- Timetables helper (`util.emitPublicEvent`): `api.cmd.make.sendScriptEvent(fileName, id, name,
--- param)` with the event name in both the id and the name slot.
local function publish()
    publishedRevision = revision
    local labels, numbers, numberLabels = M.labels()
    -- `names` keeps its original shape and meaning: the Timetables port already consumes it, and a
    -- consumer written against that shape must not break because other views were added beside it.
    local payload = {
        revision = revision,
        names = M.snapshot(),
        labels = labels,
        numbers = numbers,
        numberLabels = numberLabels,
    }
    api.cmd.sendCommand(api.cmd.make.sendScriptEvent("", EVENT_NAMES, EVENT_NAMES, payload))
end

local function onEdit(param)
    if type(param) ~= "table" then return end
    local changed = M.setName(param.group, param.station, param.terminal, param.name)
    if changed then signs.markDirty(param.group) end
    -- One line per accepted edit: in game this log is the only proof the write went through.
    debugPrint("[PlatformRenamer] edit group=" .. tostring(param.group)
        .. " station=" .. tostring(param.station)
        .. " terminal=" .. tostring(param.terminal)
        .. " name='" .. tostring(param.name) .. "'"
        .. (changed and " -> stored, " or " -> unchanged, ")
        .. tostring(M.count()) .. " named platform(s)")
end

local function handleEvent(src, id, name, param)
    -- Match on id or name: the GUI→engine channel (3 args) puts its token in id, an emitted event
    -- (4 args) puts the event name in both slots.
    if id == EDIT_CHANNEL or name == EDIT_CHANNEL then
        onEdit(param)
    elseif id == QUERY_CHANNEL or name == QUERY_CHANNEL then
        -- Someone (the window, or another mod) asks for the current names.
        debugPrint("[PlatformRenamer] query from src=" .. tostring(src)
            .. " id=" .. tostring(id) .. " -> publishing " .. tostring(M.count()) .. " name(s)")
        publish()
    end
end

local function update()
    -- Publish only when something changed: the UI adopts the payload and rebuilds nothing if it
    -- is identical to what it holds.
    if revision ~= publishedRevision then publish() end
    signs.update(state.names)
end

local function init()
    debugPrint("[PlatformRenamer] init: " .. tostring(M.count()) .. " named platform(s)")
end

local function save()
    local count = M.count()
    if count ~= lastSavedCount then
        lastSavedCount = count
        debugPrint("[PlatformRenamer] save: " .. tostring(count) .. " named platform(s)")
    end
    -- Plain strings and tables only: a userdata here makes the serialiser throw and hard-crashes
    -- the game on the next load.
    return { version = STATE_VERSION, names = state.names, signsBlocked = state.signsBlocked }
end

--- Accept a loaded state, or nil when there is nothing to adopt.
local function normalise(loaded)
    if type(loaded) ~= "table" then return nil end
    local names = type(loaded.names) == "table" and loaded.names or {}
    local blocked = {}
    if type(loaded.signsBlocked) == "table" then
        for k, v in pairs(loaded.signsBlocked) do blocked[tostring(k)] = tostring(v) end
    end
    return { version = STATE_VERSION, names = names, signsBlocked = blocked }
end

local function load(loadedState)
    -- Canonical TPF2 contract, copied from the Timetables port where it is in-game proven:
    --
    --     load = function(allState) state = allState or state end
    --
    -- A nil load must KEEP the current state. The engine calls `load` on a game script again and
    -- again (the Timetables port counted 10 522 calls in one session, and this mod's own stdout
    -- showed the same pattern), so building a fresh empty state here would wipe the names this
    -- thread already holds - which is how they went missing in game.
    local adopted = normalise(loadedState)
    if adopted ~= nil then
        -- Keep what this thread already refused (a load may carry an older copy of the list).
        for k, v in pairs(state.signsBlocked or {}) do
            if adopted.signsBlocked[k] == nil then adopted.signsBlocked[k] = v end
        end
        state = adopted
        signs.setBlockedStore(state.signsBlocked)
    end

    local count = M.count()
    if count ~= lastLoadedCount then
        lastLoadedCount = count
        -- New names from a savegame: check that every named station's signs carry them.
        signs.markAllDirty()
        debugPrint("[PlatformRenamer] load: " .. tostring(count) .. " named platform(s)")
    end
end

return {
    init = init,
    update = update,
    handleEvent = handleEvent,
    save = save,
    load = load,
}
