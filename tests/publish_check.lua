--[[
publish_check.lua - OFFLINE proof of what Platform Renamer publishes to other mods.

Not a fake of the GUI: this fakes only the ENGINE surface the engine half touches
(`api.engine.getComponent`, `api.cmd`), loads the real module, performs one edit the way the GUI
does, then asks for the names the way another mod would, and inspects the payload that would have
been emitted.

The three views must be consistent with the SAME platform:
    names  [g]["0:1"] = "Voie A"      the name alone
    numbers[g]["0:1"] = 2             the flat, 1-based platform number the player reads
    labels [g]["0:1"] = "Voie A (2)"  the name carrying its number

Run: lua tests/publish_check.lua   (from the mod root)
]]

local checks, failed = 0, 0

local function check(name, ok, detail)
    checks = checks + 1
    if ok then
        print("ok   " .. name .. (detail and ("  [" .. tostring(detail) .. "]") or ""))
    else
        failed = failed + 1
        print("FAIL " .. name .. (detail and ("  [" .. tostring(detail) .. "]") or ""))
    end
end

-- A group of two stations: the first has 2 terminals, the second 1. Flat numbering is therefore
-- 1,2 for station 0 and 3 for station 1 - the walk the game itself uses.
local ENTITY = {
    [1] = { stations = { 101, 102 } },
}

-- NOTE for anyone editing this fake: the terminals array is built 1-BASED on purpose. An earlier
-- version built it 0-based (`t[0]=...`), which made `toArray`'s `ipairs` branch stop after the element
-- at index 1 - so `#toArray(...)` came back as 1 and every label silently lost its number. The fake
-- has to look like what the helper expects, or the test invents a defect instead of finding one.
local function terminals(n)
    local t = {}
    for i = 1, n do t[i] = { id = i - 1 } end
    return t
end

local STATION = {
    [101] = { terminals = terminals(2) },
    [102] = { terminals = terminals(1) },
}

local sentCommands = {}

_G.api = {
    type = { ComponentType = { STATION_GROUP = "STATION_GROUP", STATION = "STATION" } },
    engine = {
        getComponent = function(entity, kind)
            if kind == "STATION_GROUP" then return ENTITY[entity] end
            if kind == "STATION" then return STATION[entity] end
            return nil
        end,
    },
    cmd = {
        make = {
            sendScriptEvent = function(fileName, id, name, param)
                return { fileName = fileName, id = id, name = name, param = param }
            end,
        },
        sendCommand = function(command)
            sentCommands[#sentCommands + 1] = command
        end,
    },
}

local logLines = {}
_G.debugPrint = function(line) logLines[#logLines + 1] = tostring(line) end

package.path = "res/scripts/?.lua;" .. package.path   -- the game resolves require "x" in res/scripts/
local mod = dofile("res/scripts/platform_renamer.lua")
check("the engine module loads and exposes its hooks",
    type(mod) == "table" and type(mod.handleEvent) == "function" and type(mod.save) == "function")

-- One edit, exactly the shape the GUI sends.
mod.handleEvent("platform_renamer_ui.lua", "PlatformRenamerEdit", "PlatformRenamerEdit",
    { group = 1, station = 0, terminal = 1, name = "Voie A" })
mod.handleEvent("platform_renamer_ui.lua", "PlatformRenamerEdit", "PlatformRenamerEdit",
    { group = 1, station = 1, terminal = 0, name = "Voie B" })

-- SIX CHARACTERS, not six bytes (2026-12-07): accented, Cyrillic and CJK names keep 6 letters and
-- are never cut inside a character.
for _, case in ipairs({
    { typed = "Voie Abc", kept = "Voie A" },
    { typed = "Quai éè", kept = "Quai é" },
    { typed = "Платформа", kept = "Платфо" },
    { typed = "東京駅第一番線", kept = "東京駅第一番" },
    { typed = "  1TER  ", kept = "1TER" },
}) do
    mod.handleEvent("platform_renamer_ui.lua", "PlatformRenamerEdit", "PlatformRenamerEdit",
        { group = 9, station = 0, terminal = 0, name = case.typed })
    -- Read back the way a consumer does: ask, and read the published names.
    sentCommands = {}
    mod.handleEvent("test", "PlatformRenamerQuery", "PlatformRenamerQuery", nil)
    local p = sentCommands[1] and sentCommands[1].param
    local got = p and p.names and p.names["9"] and p.names["9"]["0:0"]
    check("'" .. case.typed .. "' is stored as '" .. case.kept .. "'", got == case.kept, got)
end
mod.handleEvent("platform_renamer_ui.lua", "PlatformRenamerEdit", "PlatformRenamerEdit",
    { group = 9, station = 0, terminal = 0, name = "" })

-- A consumer asks for the names: this is the call another mod makes.
sentCommands = {}
mod.handleEvent("timetable_gs.lua", "PlatformRenamerQuery", "PlatformRenamerQuery", nil)

check("a query makes the engine publish, on the public event name",
    #sentCommands == 1 and sentCommands[1].id == "PlatformRenamer/PlatformNames",
    sentCommands[1] and sentCommands[1].id)

local payload = sentCommands[1] and sentCommands[1].param
check("the payload carries a revision", payload ~= nil and type(payload.revision) == "number",
    payload and payload.revision)
check("names keep their original shape - a consumer written for it must not break",
    payload ~= nil and payload.names["1"] ~= nil and payload.names["1"]["0:1"] == "Voie A"
    and payload.names["1"]["1:0"] == "Voie B",
    payload and payload.names and payload.names["1"] and payload.names["1"]["0:1"])
check("numbers give the flat 1-based platform the player reads",
    payload ~= nil and payload.numbers["1"]["0:1"] == 2 and payload.numbers["1"]["1:0"] == 3,
    payload and payload.numbers and payload.numbers["1"]
    and (tostring(payload.numbers["1"]["0:1"]) .. "/" .. tostring(payload.numbers["1"]["1:0"])))
check("labels give the ready-to-print form, name carrying its number",
    payload ~= nil and payload.labels["1"]["0:1"] == "Voie A (2)"
    and payload.labels["1"]["1:0"] == "Voie B (3)",
    payload and payload.labels and payload.labels["1"] and payload.labels["1"]["0:1"])
check("numberLabels give the number-first form, for a column that aligns on the platform number",
    payload ~= nil and payload.numberLabels["1"]["0:1"] == "2 (Voie A)"
    and payload.numberLabels["1"]["1:0"] == "3 (Voie B)",
    payload and payload.numberLabels and payload.numberLabels["1"]
    and payload.numberLabels["1"]["0:1"])
check("the three views describe the SAME platform - one name, one number, one label",
    payload.labels["1"]["0:1"] == payload.names["1"]["0:1"] .. " (" .. payload.numbers["1"]["0:1"] .. ")")

-- An unknown group must not invent a label.
_G.api.engine.getComponent = function() return nil end
mod.handleEvent("platform_renamer_ui.lua", "PlatformRenamerEdit", "PlatformRenamerEdit",
    { group = 99, station = 0, terminal = 0, name = "Voie Z" })
sentCommands = {}
mod.handleEvent("x", "PlatformRenamerQuery", "PlatformRenamerQuery", nil)
payload = sentCommands[1] and sentCommands[1].param
check("an unreadable group still publishes the NAME",
    payload ~= nil and payload.names["99"]["0:0"] == "Voie Z",
    payload and payload.names and payload.names["99"] and payload.names["99"]["0:0"])
check("...but never an invented number or label for it",
    payload ~= nil and (payload.labels["99"] == nil) and (payload.numbers["99"] == nil)
    and (payload.numberLabels["99"] == nil),
    payload and tostring(payload.labels["99"]))

-- The state that goes into the savegame must be primitives only: a userdata there hard-crashes.
local saved = mod.save()
local primitivesOnly = true
for groupKey, byStation in pairs(saved.names or {}) do
    if type(groupKey) ~= "string" then primitivesOnly = false end
    for k, v in pairs(byStation) do
        if type(k) ~= "string" or type(v) ~= "string" then primitivesOnly = false end
    end
end
check("what is saved is strings and tables only (a userdata would crash the game)",
    primitivesOnly and type(saved.version) == "number")

-- THE TWO COPIES OF THE TRANSLATIONS: `strings.lua` (what the game reads) and
-- `res/scripts/platform_renamer_strings.lua` (what the UI script reads itself, since the game's `_`
-- put raw keys on screen on 2026-12-01). They must never drift apart.
do
    local env = setmetatable({}, { __index = _G })
    local chunk = assert(loadfile("strings.lua", "t", env))
    chunk()
    local game = env.data()
    local own = dofile("res/scripts/platform_renamer_strings.lua")
    local diffs = {}
    local function compare(a, b, side)
        for lang, keys in pairs(a) do
            for key, text in pairs(keys) do
                local other = b[lang] and b[lang][key]
                if other ~= text then
                    diffs[#diffs + 1] = lang .. "." .. key .. " (" .. side .. ")"
                end
            end
        end
    end
    compare(game, own, "strings.lua -> module")
    compare(own, game, "module -> strings.lua")
    check("strings.lua and platform_renamer_strings.lua hold the same texts", #diffs == 0,
        table.concat(diffs, ", "))
    local langs, keys = 0, 0
    for _, k in pairs(own) do langs = langs + 1; for _ in pairs(k) do keys = keys + 1 end end
    check("and the module carries every game language (13 x 8 texts)", langs == 13 and keys == 104,
        langs .. " language(s), " .. keys .. " text(s)")
end

print(string.format("\n%d checks, %d failed", checks, failed))
os.exit(failed == 0 and 0 or 1)
