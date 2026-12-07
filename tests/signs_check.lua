--[[
tests/signs_check.lua - the platform names on the station signs (res/scripts/platform_renamer_signs.lua).

Two halves, checked against fakes:
  * RESOURCE: the loadConstruction wrapper, on a fake modular station whose numbering is the vanilla
    one (setPlatformNumber / platformCallback / terminateConstructionHook), with a vanilla-like module
    and a French-platform-like module (which also adds models from its callback: it must run once);
  * ENGINE: the sync rebuilds a construction once with the construction-local keys, leaves it alone
    when it already carries them, and stops after MAX_FAILED_UPGRADES when the engine drops them.

Run it from the mod root:   lua tests/signs_check.lua
]]

package.path = "res/scripts/?.lua;" .. package.path

local log = {}
debugPrint = function(text) log[#log + 1] = tostring(text) end

local failed, passed = 0, 0
local function check(cond, what)
    if cond then passed = passed + 1 else failed = failed + 1; print("FAIL: " .. what) end
end

local signs = require "platform_renamer_signs"

------------------------------------------------------------
-- RESOURCE half
------------------------------------------------------------

-- A cut-down modular_station.con: two platform modules on slot (1,1) and (3,1), one station.
local function fakeStationCon()
    return {
        type = "RAIL_STATION",
        updateFn = function(params)
            local result = { models = {}, labelText = {}, stations = {}, terminalGroups = {} }
            result.setPlatformNumber = {}
            result.addPlatformCallback = function(i, j, callback)
                if result.setPlatformNumber[i] == nil then result.setPlatformNumber[i] = {} end
                if result.setPlatformNumber[i][j] == nil then result.setPlatformNumber[i][j] = {} end
                table.insert(result.setPlatformNumber[i][j], callback)
            end
            result.platformCallback = function(i, j, left, n, station)
                if result.setPlatformNumber[i] ~= nil and result.setPlatformNumber[i][j] ~= nil then
                    for _, fn in pairs(result.setPlatformNumber[i][j]) do fn(left, n, station) end
                end
            end
            result.terminateConstructionHook = function()
                -- vanilla: terminals numbered in order, `station` = index in result.stations
                local tgs = {
                    { callbacks = { function(n, s) result.platformCallback(1, 1, true, n, s) end } },
                    { callbacks = { function(n, s) result.platformCallback(3, 1, false, n, s) end } },
                    { callbacks = { function(n, s) result.platformCallback(5, 1, false, n, s) end } },
                }
                local station = { terminals = {}, tag = 2 }
                for k, tg in ipairs(tgs) do
                    table.insert(result.terminalGroups, tg)
                    table.insert(station.terminals, k - 1)
                    for _, fn in pairs(tg.callbacks) do fn(#station.terminals, 0) end
                end
                table.insert(result.stations, station)
            end
            return result
        end,
    }
end

local function vanillaModule(result, i, j)
    local num1 = #result.models
    result.models[#result.models + 1] = { id = "perron" }
    result.addPlatformCallback(i, j, function(left, n, station)
        local ns = tostring(n)
        if result.labelText[num1] == nil then result.labelText[num1] = { "", "", "", "" } end
        if left then result.labelText[num1][3] = ns else result.labelText[num1][1] = ns end
    end)
    return num1
end

local frAssets = 0
local function frenchModule(result, i, j)
    local num1 = #result.models
    result.models[#result.models + 1] = { id = "fr_quai" }
    result.addPlatformCallback(i, j, function(left, n, station)
        local ns = tostring(n)
        if result.labelText[num1] == nil then result.labelText[num1] = { "", "", "", "" } end
        result.labelText[num1][1] = ns
        frAssets = frAssets + 1          -- the French platform adds its furniture here
    end)
    return num1
end

local function mathModule(result, i, j)
    local num1 = #result.models
    result.models[#result.models + 1] = { id = "maths" }
    result.addPlatformCallback(i, j, function(left, n, station)
        result.labelText[num1] = { string.format("%d", n), (n % 2 == 0) and "even" or "odd" }
    end)
    return num1
end

local function build(fileName, params)
    local con = signs.onLoadConstruction(fileName, fakeStationCon())
    local result = con.updateFn(params)
    local a = vanillaModule(result, 1, 1)
    local b = frenchModule(result, 3, 1)
    local c = mathModule(result, 5, 1)
    result.terminateConstructionHook()
    return result, a, b, c
end

-- 1. No names: the vanilla numbers.
local r, a, b, c = build("res/construction/station/rail/modular_station/modular_station.con", { year = 1990 })
check(r.labelText[a][3] == "1", "no names: vanilla module prints 1")
check(r.labelText[b][1] == "2", "no names: French module prints 2")
check(r.labelText[c][1] == "3", "no names: maths module prints 3")
check(frAssets == 1, "no names: French callback ran once")

-- 2. Names on terminals 0 and 2 of station 0.
frAssets = 0
r, a, b, c = build("res/construction/station/rail/modular_station/modular_station.con",
    { platformRenamer = { ["0:0"] = "A", ["0:1"] = "2bis", ["0:2"] = "Z" } })
check(r.labelText[a][3] == "A", "names: vanilla module prints the name")
check(r.labelText[b][1] == "2bis", "names: French module prints the name")
check(frAssets == 1, "names: French callback still ran once (no duplicated furniture)")
check(r.labelText[c][1] == "3" and r.labelText[c][2] == "odd", "names: a module computing with n gets its number back")

-- 3. ALL-IN-ONE: a station of any file is wrapped by its type; anything else is not.
local plain = fakeStationCon()
plain.type = "STREET_CONSTRUCTION"
local original = plain.updateFn
check(signs.onLoadConstruction("res/construction/asset/some_fountain.con", plain).updateFn == original,
    "not a station: left untouched")
frAssets = 0
r, a, b = build("res/construction/station/rail/some_mod/whatever_station.con",
    { platformRenamer = { ["0:0"] = "A", ["0:1"] = "2bis" } })
check(r.labelText[a][3] == "A" and r.labelText[b][1] == "2bis" and frAssets == 1,
    "unknown station file with the vanilla numbering: callback swapped")
local function hasLog(text)
    for _, line in ipairs(log) do if line:find(text, 1, true) then return true end end
    return false
end
check(hasLog("whatever_station.con: vanilla numbering, callback swapped"), "the log names the method once")

-- 4. Junk params do not break the build.
frAssets = 0
r, a = build("res/construction/station/rail/modular_station/modular_station.con", { platformRenamer = "oops" })
check(r.labelText[a][3] == "1", "junk param: vanilla numbers")

-- 5. RELABELLED stations (2026-12-03): MUS, Gare Ultime, FTS. Their signs show the 1-based index of
-- the platform's terminal group; the wrapper rewrites those labels after the construction's hook.

-- MUS-like (mus.con:406-515): the hook numbers the tracks, groups them by type (pax 0 and 2,
-- cargo 1), then writes {nr, nr} on the kept number signs. A station-name sign says "2".
local function fakeMus()
    return { updateFn = function(params)
        local result = { models = {}, labelText = {}, stations = {}, terminalGroups = {} }
        result.terminateConstructionHook = function()
            local types = { pax = {}, cargo = {} }
            for k, kind in ipairs({ "pax", "cargo", "pax" }) do
                result.terminalGroups[#result.terminalGroups + 1] = { terminals = {} }
                table.insert(types[kind], #result.terminalGroups - 1)
                result.models[#result.models + 1] = { id = "mus/signs/platform_signs_nr.mdl", nr = tostring(#result.terminalGroups) }
            end
            result.models[#result.models + 1] = { id = "mus/signs/station_name_sign.mdl" }
            result.stations = { { terminals = types.pax, tag = 1 }, { terminals = types.cargo, tag = 2 } }
            for i, m in ipairs(result.models) do
                if m.nr then result.labelText[i - 1] = { m.nr, m.nr } end
            end
            result.labelText[#result.models - 1] = { "2" }
        end
        return result
    end }
end
local mus = signs.onLoadConstruction("res/construction/station/rail/mus.con", fakeMus())
r = mus.updateFn({ platformRenamer = { ["0:1"] = "Voie C", ["1:0"] = "Fret" } })
r.terminateConstructionHook()
check(r.labelText[0][1] == "1" and r.labelText[0][2] == "1", "MUS: unnamed track 1 keeps its number")
check(r.labelText[1][1] == "Fret" and r.labelText[1][2] == "Fret", "MUS: track 2 = cargo station 1:0")
check(r.labelText[2][1] == "Voie C" and r.labelText[2][2] == "Voie C", "MUS: track 3 = second pax platform 0:1")
check(r.labelText[3][1] == "2", "MUS: a station-name sign saying '2' is not a number sign")
r = signs.onLoadConstruction("res/construction/station/rail/mus.con", fakeMus()).updateFn({ year = 1990 })
r.terminateConstructionHook()
check(r.labelText[2][1] == "3", "MUS without names: untouched")

-- Gare Ultime-like (ust.lua): the sign modules write labels BEFORE the hook (era_c: two faces, ""
-- for an absent side; era_b: {nr, nr}); the hook adds a pax, a street and a cargo station.
local function fakeUst()
    return { updateFn = function(params)
        local result = { models = {}, labelText = {}, stations = {}, terminalGroups = {} }
        result.terminateConstructionHook = function()
            result.stations = {
                { terminals = { 0, 1 }, tag = 1 },
                { terminals = {}, tag = 2 },
                { terminals = { 2 }, tag = 3, isCargo = true },
            }
            result.terminalGroups = { {}, {}, {} }
        end
        return result
    end }
end
local ust = signs.onLoadConstruction("res/construction/station/rail/ust/ust.con", fakeUst())
r = ust.updateFn({ platformRenamer = { ["0:1"] = "Quai B", ["2:0"] = "Marchandises" } })
r.labelText[#r.models] = { "2", "2", "", "" }
r.models[#r.models + 1] = { id = "station/rail/asset/era_c_perron_number.mdl" }
r.labelText[#r.models] = { "3", "3" }
r.models[#r.models + 1] = { id = "station/rail/asset/era_b_sign_nr_l.mdl" }
r.labelText[#r.models] = { "1", "1", "2", "2" }
r.models[#r.models + 1] = { id = "station/rail/asset/era_c_perron_number.mdl" }
r.terminateConstructionHook()
check(r.labelText[0][1] == "Quai B" and r.labelText[0][3] == "", "UST: era_c face 7 named, the empty face stays empty")
check(r.labelText[1][1] == "Marchandises", "UST: era_b sign of the cargo track named (station 2:0)")
check(r.labelText[2][1] == "1" and r.labelText[2][3] == "Quai B", "UST: a two-sided sign: 1 unnamed, 2 named")

-- FTS-like (station.con _groupTerminals): one terminal group per terminal t; passengers first.
-- Terminal 2 is cargo. Signs: {n, "↑"} and the French {n, n, n, n}; a copy of FTS that already
-- wrote a name itself is left as it is.
local function fakeFts()
    return { updateFn = function(params)
        local result = { models = {}, labelText = {}, stations = {}, terminalGroups = {} }
        result.terminateConstructionHook = function()
            result.stations = { { terminals = { 0, 2 }, tag = 2 }, { terminals = { 1 }, tag = 1 } }
        end
        return result
    end }
end
r = signs.onLoadConstruction("res/construction/station/rail/lollo_freestyle_train_station/station.con", fakeFts())
    .updateFn({ platformRenamer = { ["0:1"] = "Voie 3", ["1:0"] = "Cargo" } })
r.models = { { id = "lollo_freestyle_train_station/asset/era_c_perron_number.mdl" },
    { id = "lollo_freestyle_train_station/asset/french_quay_numero_voie.mdl" },
    { id = "lollo_freestyle_train_station/asset/cargo_perron_number.mdl" },
    { id = "lollo_freestyle_train_station/roofs/era_a_perron_number_hanging.mdl" } }
r.labelText = { [0] = { "3", "↑" }, [1] = { "3", "3", "3", "3" }, [2] = { "2", "↑" }, [3] = { "Déjà nommé", "Déjà nommé" } }
r.terminateConstructionHook()
check(r.labelText[0][1] == "Voie 3" and r.labelText[0][2] == "↑", "FTS: terminal 3 named, the arrow kept")
check(r.labelText[1][4] == "Voie 3", "FTS: the French sign, all four faces")
check(r.labelText[2][1] == "Cargo", "FTS: cargo terminal 2 = station 1:0")
check(r.labelText[3][1] == "Déjà nommé", "FTS: a name the station wrote itself stays")

-- The number-sign test, and a broken result that must not throw.
check(signs.isNumberSign("x/era_b_sign_nr_r.mdl") and not signs.isNumberSign("x/station_name.mdl")
    and not signs.isNumberSign("x/nrw_clock.mdl"), "number signs recognised by their model id")
r = signs.onLoadConstruction("res/construction/station/rail/mus.con", { updateFn = function() return { labelText = 5 } end })
    .updateFn({ platformRenamer = { ["0:0"] = "x" } })
check(pcall(r.terminateConstructionHook), "a result without models: the hook still runs, nothing thrown")

-- 6. ALL-IN-ONE best guess: an unknown station with its own numbering (FTS-like, no callback).
local guessed = fakeFts()
guessed.type = "RAIL_STATION"
r = signs.onLoadConstruction("res/construction/station/rail/unknown/odd.con", guessed)
    .updateFn({ platformRenamer = { ["1:0"] = "Cargo" } })
r.models = { { id = "x/perron_number.mdl" }, { id = "x/station_name.mdl" } }
r.labelText = { [0] = { "2" }, [1] = { "2" } }
r.terminateConstructionHook()
check(r.labelText[0][1] == "Cargo" and r.labelText[1][1] == "2", "best guess: the number sign named, the name sign not")
check(hasLog("odd.con: relabelled (best guess), 1 number label(s) renamed"), "best guess: logged with its count")
local bare = fakeFts()
bare.type = "RAIL_STATION"
r = signs.onLoadConstruction("res/construction/station/rail/unknown/bare.con", bare)
    .updateFn({ platformRenamer = { ["0:0"] = "A" } })
r.terminateConstructionHook()
check(hasLog("bare.con: relabelled (best guess), no number sign recognised"), "nothing recognised: said so")

-- EXCLUDED: neither wrapped nor rebuilt.
table.insert(signs.EXCLUDED, "station/rail/unknown/odd.con")
local ex = fakeFts()
ex.type = "RAIL_STATION"
local exFn = ex.updateFn
check(signs.onLoadConstruction([[C:\x\res\construction\station\rail\unknown\odd.con]], ex).updateFn == exFn
    and signs.isRebuildable("station/rail/unknown/odd.con") == false, "excluded: not wrapped, not rebuilt")
table.remove(signs.EXCLUDED)

------------------------------------------------------------
-- ENGINE half
------------------------------------------------------------

-- Group 500 holds station entities 10 (passengers) and 11 (cargo). Construction 900 holds them in the
-- other order: cargo first. A name on the group's pair "0:1" (station 10, terminal 1) must reach the
-- construction as "1:1".
local constructions = {
    [900] = { fileName = "station/rail/modular_station/modular_station.con", stations = { 11, 10 }, params = { seed = 7, modules = { [1] = { name = "x" } } } },
}
local upgrades = {}
local keepParams = true
api = {
    type = { ComponentType = { STATION_GROUP = "SG", CONSTRUCTION = "CON" } },
    engine = {
        getComponent = function(id, kind)
            if kind == "SG" and id == 500 then return { stations = { 10, 11 } } end
            if kind == "CON" then return constructions[id] end
            return nil
        end,
        system = {
            stationGroupSystem = { getStationGroup = function(st) return 500 end },
            streetConnectorSystem = {
                getStation2ConstructionMap = function() return { [10] = 900, [11] = 900 } end,
                -- per station, answering from whatever the map mock says (the map itself is only
                -- the fallback; mapCalls counts how often it is built)
                getConstructionEntityForStation = function(st)
                    return api.engine.system.streetConnectorSystem.getStation2ConstructionMap()[st]
                end,
            },
        },
    },
}
game = { interface = { upgradeConstruction = function(conId, fileName, params)
    upgrades[#upgrades + 1] = { conId = conId, fileName = fileName, params = params }
    local con = constructions[conId]
    con.params = keepParams and params or { modules = params.modules }
    return conId
end } }

local names = { ["500"] = { ["0:1"] = "Voie A" } }
local function tick(n) for _ = 1, n do signs.update(names) end end

signs.markAllDirty()
tick(1)
check(#upgrades == 1, "load: one rebuild")
local p = upgrades[1] and upgrades[1].params or {}
check(p.platformRenamer and p.platformRenamer["1:1"] == "Voie A", "load: group pair 0:1 became construction pair 1:1")
check(p.seed == nil, "load: seed dropped from the params")
check(p.modules and p.modules[1] and p.modules[1].name == "x", "load: modules kept")

tick(700)
check(#upgrades == 1, "names already on the construction: no second rebuild")

-- An edit: debounced, then one rebuild.
names["500"]["0:1"] = "Voie B"
signs.markDirty(500)
check(#upgrades == 1, "edit: nothing rebuilt inside the event itself")
tick(1)
check(#upgrades == 2, "edit: rebuilt on the very next tick (~0.2 s), not 20 ticks later")
tick(20)
check(#upgrades == 2, "edit: and only once")

-- Clearing every name removes the param.
names = {}
signs.markDirty(500)
tick(25)
check(#upgrades == 3 and upgrades[3].params.platformRenamer == nil, "cleared: param removed")

-- An engine that drops the param: two tries, then left alone.
keepParams = false
names = { ["500"] = { ["0:0"] = "Quai 1" } }
signs.markDirty(500)
tick(25)
signs.markDirty(500)
tick(25)
signs.markDirty(500)
tick(25)
tick(1300)
check(#upgrades == 5, "dropped by the engine: tried twice, then stopped (got " .. tostring(#upgrades - 3) .. ")")

-- Without game.interface (another Lua state): nothing happens, nothing throws.
local saved = game
game = nil
signs.markAllDirty()
tick(1)
check(#upgrades == 5, "no game.interface: no rebuild")
game = saved

-- NL Modular Station (1957064125): its own .con, the vanilla numbering - wrapped and rebuilt.
check(signs.isSupported("res/construction/station/rail/modular_station/oppie_ns_station.con") == true, "NL Modular: wrapped")
check(signs.isRebuildable("station/rail/modular_station/oppie_ns_station.con") == true, "NL Modular: rebuilt")
-- MUS (1991928620), Gare Ultime and FTS number their platforms their own way: relabelled, rebuilt.
for _, f in ipairs({ "station/rail/mus.con", "station/rail/ust/ust.con",
    "station/rail/lollo_freestyle_train_station/station.con" }) do
    check(signs.isSupported("res/construction/" .. f) == true and signs.isRelabelled(f) == true
        and signs.usesPlatformCallback(f) == false and signs.isRebuildable(f) == true, f .. ": relabelled and rebuilt")
end
check(signs.isSupported("station/rail/some_other_station.con") == false
    and signs.isSupported("station/rail/some_other_station.con", "RAIL_STATION") == true
    and signs.isSupported("station/water/harbor_x.con", "HARBOR") == true
    and signs.isSupported("station/street/bus_x.con", "STREET_STATION") == false,
    "all-in-one: wrapped by type (rail, harbour), not a bus station")
check(signs.isRebuildable("station/rail/some_other_station.con") == true, "all-in-one: any station rebuilt")
-- Pz7 JP platforms (mod.io 4853748 / 4853805): copies of modular_station.con in the same folder,
-- the vanilla numbering. Seen in game: construction 631 skipped as "not supported" (2026-12-03).
for _, f in ipairs({ "station/rail/modular_station/Pz7_JP_Station_Platform_2.con",
    "C:/Users/Public/mod.io/6791/mods/4853805/res/construction/station/rail/modular_station/Pz7_JPPlatforms_vol1.con",
    [[C:\mods\x\res\construction\station\rail\modular_station\copy.con]] }) do
    check(signs.usesPlatformCallback(f) and signs.isRebuildable(f) and not signs.isRelabelled(f),
        "vanilla folder: " .. f .. " wrapped and rebuilt")
end
check(not signs.isSupported("station/rail/modular_station/readme.txt"), "vanilla folder: only .con files")
frAssets = 0
r, a, b = build("res/construction/station/rail/modular_station/Pz7_JP_Station_Platform_2.con",
    { platformRenamer = { ["0:0"] = "A", ["0:1"] = "2bis" } })
check(r.labelText[a][3] == "A" and r.labelText[b][1] == "2bis" and frAssets == 1,
    "Pz7 copy: the names reach the signs, French callback once")
local noCallback = { updateFn = function() return { models = {}, labelText = { [0] = { "1" } } } end }
r = signs.onLoadConstruction("res/construction/station/rail/modular_station/other.con", noCallback)
    .updateFn({ platformRenamer = { ["0:0"] = "A" } })
check(r.labelText[0][1] == "1", "a copy without the vanilla numbering: left alone")

constructions[900].fileName = "station/rail/lollo_freestyle_train_station/station.con"
keepParams = true
names = { ["500"] = { ["0:2"] = "Voie FTS" } }
signs.markDirty(500)
tick(25)
check(#upgrades == 6 and upgrades[6].params.platformRenamer and upgrades[6].params.platformRenamer["1:2"] == "Voie FTS",
    "FTS: rebuilt with construction pair 1:2")

-- A refused upgrade (the engine asserted, then threw): tried once, never again, and remembered in
-- the persistent store handed in by the engine half - a reload does not try it again either.
local store = {}
signs.setBlockedStore(store)
constructions[901] = { fileName = "station/rail/lollo_freestyle_train_station/station.con", stations = { 10, 11 }, params = { seed = 1 } }
api.engine.system.streetConnectorSystem.getStation2ConstructionMap = function() return { [10] = 901, [11] = 901 } end
names = { ["500"] = { ["0:3"] = "Voie X" } }
local throws = 0
local savedUpgrade = game.interface.upgradeConstruction
game.interface.upgradeConstruction = function() throws = throws + 1; error("platform_renamer_signs.lua:262: internal error") end
local logBefore = #log
signs.markDirty(500)
tick(25)
signs.markAllDirty()
tick(1300)
check(throws == 1, "refused upgrade: not retried this session (got " .. tostring(throws) .. ")")
check(store["901"] ~= nil and store["901"]:find("station.con: internal error", 1, true) ~= nil,
    "refused upgrade: remembered in the persistent store as 'file: reason' (got " .. tostring(store["901"]) .. ")")
local refusals = 0
for i = logBefore + 1, #log do if log[i]:find("refused by the engine", 1, true) then refusals = refusals + 1 end end
check(refusals == 1, "refused upgrade: one log line")

-- After a reload: a fresh module (empty session memory) given the saved store leaves it alone.
package.loaded["platform_renamer_signs"] = nil
local fresh = require "platform_renamer_signs"
fresh.setBlockedStore({ ["901"] = store["901"] })
fresh.markAllDirty()
fresh.update(names)
check(throws == 1, "reload: a construction refused before is not sent again")
-- ...while a construction not in the store is still rebuilt.
fresh.setBlockedStore({})
fresh.markAllDirty()
fresh.update(names)
check(throws == 2, "reload: without the entry it is tried (store is what protects it)")
game.interface.upgradeConstruction = savedUpgrade

-- Constructions are asked station by station; the whole map is only built when that call fails.
do
    local scs = api.engine.system.streetConnectorSystem
    local perStation, mapCalls = scs.getConstructionEntityForStation, 0
    local mapOf = function() mapCalls = mapCalls + 1; return { [10] = 902, [11] = 902 } end
    constructions[902] = { fileName = "station/rail/modular_station/modular_station.con", stations = { 10, 11 }, params = { seed = 1 } }
    scs.getStation2ConstructionMap = mapOf
    local before = #upgrades
    fresh.setBlockedStore({})
    fresh.markAllDirty()
    fresh.update(names)
    check(#upgrades == before + 1 and upgrades[#upgrades].conId == 902, "per station: construction found")
    -- the per-station mock reads the map mock, once per station: 2 calls, no extra map build
    check(mapCalls == 2, "per station: no whole-map build on top (got " .. tostring(mapCalls) .. ")")
    scs.getConstructionEntityForStation = function() error("missing") end
    constructions[902].params = { seed = 1 }
    mapCalls = 0
    fresh.markAllDirty()
    fresh.update(names)
    check(#upgrades == before + 2 and upgrades[#upgrades].conId == 902, "fallback: found through the map")
    check(mapCalls == 1, "fallback: map built once per pass (got " .. tostring(mapCalls) .. ")")
    scs.getConstructionEntityForStation = perStation
end

-- Only params.platformRenamer is read: a params table that explodes when walked is never walked.
do
    local walked = false
    local params = setmetatable({ platformRenamer = { ["0:3"] = "Voie X" } }, {
        __pairs = function() walked = true; return next, {}, nil end })
    constructions[902].params = params
    local before = #upgrades
    fresh.markAllDirty()
    fresh.update(names)
    check(#upgrades == before, "current names read from params.platformRenamer: no rebuild needed")
    check(not walked, "current names: the rest of the params is not walked")
end

print(string.format("signs_check: %d checks, %d failed", passed + failed, failed))
if failed > 0 then
    for _, line in ipairs(log) do print("  log: " .. line) end
    os.exit(1)
end
