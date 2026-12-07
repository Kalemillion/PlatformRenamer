--[[
platform_renamer_signs.lua - the platform names on the station's own signs.

TPF2 paints a platform number on the platform signs while it builds a station: the construction
script numbers its terminals and hands the number to every platform module, which writes
`tostring(n)` into `result.labelText`. A construction script cannot read the game state, so the
only way to show a NAME there is to give it to the construction, as a construction parameter.
Two halves, in two different Lua states:

1. RESOURCE state (mod.lua `runFn`): `M.onLoadConstruction`, a `loadConstruction` modifier, wraps
   the `updateFn` of the supported station constructions. When the construction's params carry
   `platformRenamer = { ["c:t"] = "name" }`, the wrapper swaps `result.platformCallback` - the one
   function the vanilla numbering calls, looked up on `result` at call time - for one that hands
   the NAME to the module callbacks instead of the number. Every module that writes
   `tostring(n)` then prints the name; nothing is called twice (some modules, such as the French
   platforms, also add models from that callback).

2. ENGINE state (the game script): `M.markDirty` / `M.update` rebuild the station construction
   (`game.interface.upgradeConstruction`, same modules, same params, plus the names) when the
   names it carries differ from the stored ones.

Keys
----
The names are stored per station GROUP ("station:terminal", both 0-based, the line-stop pair). A
construction numbers its OWN stations: the callback receives `station` = the 0-based index in the
construction's `result.stations` (= `CONSTRUCTION.stations` once built) and `n` = the 1-based
terminal number inside that station. So the params use "c:t" with c the construction-local station
index and t = n - 1; `M.update` converts from the group's pair to that one.

Supported constructions
-----------------------
- `SUPPORTED`: constructions whose numbering goes through `result.platformCallback(i, j, left, n,
  station)` (the vanilla modular rail station, and every platform module that plugs into it). The
  modifier swaps that callback. Every .con in `station/rail/modular_station/` counts too (the
  copies that platform mods ship, see VANILLA_FOLDER).
- `RELABELLED` (2026-12-03): constructions with their own numbering, where the sign shows the
  1-based index k of the platform's TERMINAL GROUP (`result.terminalGroups[k]`). The modifier wraps
  their `terminateConstructionHook`: once the original has run, every label of a number-sign model
  whose text is "k" gets the name of the platform k is - found through `result.stations[s].terminals[p]
  == k - 1`, key "(s-1):(p-1)". Checked for:
    * MUS (Workshop 1991928620, mus.con:406-515): `nr = tostring(#result.terminalGroups)` on
      `mus/signs/platform_signs_nr.mdl`, then `result.stations[..].terminals` holds `#terminalGroups - 1`.
    * Gare Ultime (ust.con:453, ust.lua:585-685): `trackGroup.left/right = #params.trackGroup` on
      `era_a_perron_number`, `era_b_sign_nr_l/r`, `era_c_perron_number`; stations hold the 0-based index.
    * Freestyle Train Station (Workshop 2363493916, station.con `_groupTerminals`): one terminal group
      per terminal t, the signs (`*_perron_number*.mdl`, `french_quay_numero_voie.mdl`) show t.
      Its modules no longer need to read `params.platformRenamer` themselves; a copy that still does
      writes the names first, and the relabelling then finds no digit to replace.

ALL-IN-ONE (2026-12-03, at the user's request): the lists above are no longer a gate. EVERY
construction whose `type` is RAIL_STATION or HARBOR is wrapped, and every station construction that
carries a named platform is rebuilt. The method is chosen from what the station builds:
  1. listed in RELABELLED                         -> relabelling (checked mods);
  2. its result has the vanilla `platformCallback` -> the callback swap (safe, as for vanilla);
  3. anything else                                -> the same relabelling, as a best guess. Only labels
     that are exactly "k" on a number-sign model, with k a terminal group of a platform, change.
A station that numbers another way may show a wrong name (signs only - never the save or the lines):
put its file in EXCLUDED and it is neither wrapped nor rebuilt again. Each station file says once in
the log which method it got and how many labels changed.
]]

local M = {}

M.PARAM_KEY = "platformRenamer"

-- Construction file names as the CONSTRUCTION component spells them ("station/rail/x.con"); the
-- modifier receives "res/construction/station/rail/x.con", hence the suffix match.
local SUPPORTED = {
    "station/rail/modular_station/modular_station.con",
    -- NL Modular Station (Workshop 1957064125): its own .con, but the vanilla numbering verbatim -
    -- `result.setPlatformNumber` / `addPlatformCallback` / `platformCallback(i, j, left, n, station)`
    -- (oppie_ns_station.con:420-428, called from its terminateConstructionHook:913/954), and its
    -- platform modules write `tostring(n)` from that callback. Checked 2026-12-03.
    "station/rail/modular_station/oppie_ns_station.con",
}
local RELABELLED = {
    "station/rail/mus.con",                                       -- MUS, Workshop 1991928620
    "station/rail/ust/ust.con",                                   -- Gare Ultime
    "station/rail/lollo_freestyle_train_station/station.con",     -- Freestyle Train Station
}

-- Never wrapped, never rebuilt: stations whose signs came out wrong with the guess (suffix match,
-- as for the lists above). Empty until a station needs it.
local EXCLUDED = {
}
M.EXCLUDED = EXCLUDED   -- the same table, for the tests

-- `type` of the constructions wrapped by the all-in-one rule.
local STATION_TYPES = { RAIL_STATION = true, HARBOR = true }

-- An upgrade that does not keep the names is retried this many times per construction and set of
-- names, then left alone for the session: a rebuild is expensive and must never loop.
local MAX_FAILED_UPGRADES = 2
-- Ticks to wait after the last edit before rebuilding, and between two full passes that catch a
-- station the player rebuilt in the station builder. The engine calls `update` about 5 times a
-- second: 20 ticks made a rename take ~4 s to reach the signs, which the user found far too slow
-- (2026-12-07, "> 3 s"). An edit arrives once per Enter, never as a burst, so the rebuild now runs
-- on the very next tick.
local DEBOUNCE_TICKS = 1
local FULL_PASS_TICKS = 600

local function endsWith(s, suffix)
    return type(s) == "string" and #s >= #suffix and s:sub(-#suffix) == suffix
end

local function anySuffix(list, fileName)
    for _, suffix in ipairs(list) do
        if endsWith(fileName, suffix) then return true end
    end
    return false
end

-- Every .con in the vanilla station's folder (2026-12-03). Platform mods ship their own copy of
-- modular_station.con there - Pz7 JP platforms: `Pz7_JP_Station_Platform_2.con`,
-- `Pz7_JPPlatforms_vol1.con` (mod.io 4853748 / 4853805), the vanilla numbering verbatim (lines
-- 294-305, 643, 785-923) - and a station built with one of their modules is built from that copy:
-- in game, a "vanilla" station whose signs never changed was construction 631, Pz7_JP_Station_Platform_2.con.
-- Listing them one by one does not scale, so the folder is enough. A copy WITHOUT the vanilla numbering
-- costs nothing: `M.wrapResult` leaves a result without `platformCallback` alone, and its rebuild only
-- stores the names in its params.
local VANILLA_FOLDER = "station/rail/modular_station/"

local function inVanillaFolder(fileName)
    if type(fileName) ~= "string" then return false end
    local f = string.gsub(fileName, "\\", "/")
    return string.find(f, VANILLA_FOLDER, 1, true) ~= nil and endsWith(f, ".con")
end

--- Numbering through `platformCallback`: the callback is swapped.
function M.usesPlatformCallback(fileName)
    if M.isRelabelled(fileName) then return false end
    return anySuffix(SUPPORTED, fileName) or inVanillaFolder(fileName)
end

--- Own numbering by terminal group: the labels are rewritten after the construction's hook.
function M.isRelabelled(fileName)
    return anySuffix(RELABELLED, fileName)
end

function M.isExcluded(fileName)
    return anySuffix(EXCLUDED, type(fileName) == "string" and string.gsub(fileName, "\\", "/") or fileName)
end

--- Wrapped by the modifier (resource half): a station by its `type`, or a known file.
function M.isSupported(fileName, constructionType)
    if M.isExcluded(fileName) then return false end
    return STATION_TYPES[constructionType] == true or M.usesPlatformCallback(fileName) or M.isRelabelled(fileName)
end

--- Rebuilt with the names (engine half): any station construction of a named group, unless excluded.
--- (The engine half only ever looks at constructions holding a station of a named group, and names
--- exist only on rail and water stations.)
function M.isRebuildable(fileName)
    return type(fileName) == "string" and fileName ~= "" and not M.isExcluded(fileName)
end

local function keyOf(stationIdx, terminalIdx)
    return tostring(stationIdx) .. ":" .. tostring(terminalIdx)
end

------------------------------------------------------------------------------------------------
-- RESOURCE half: the construction wrapper
------------------------------------------------------------------------------------------------

--- The names a construction was given, or nil. Only strings are kept.
local function namesOf(params)
    local raw = type(params) == "table" and params[M.PARAM_KEY] or nil
    if type(raw) ~= "table" then return nil end
    local out, any = {}, false
    for k, v in pairs(raw) do
        if type(v) == "string" and v ~= "" then out[tostring(k)] = v; any = true end
    end
    return any and out or nil
end

--- Make the numbering hand `names` to the platform modules. Exposed for the tests.
function M.wrapResult(result, names)
    if type(result) ~= "table" or names == nil then return result end
    local original = result.platformCallback
    if type(original) ~= "function" then return result end
    result.platformCallback = function(i, j, left, n, station)
        local name = type(n) == "number" and names[keyOf(station, n - 1)] or nil
        local fns = name ~= nil and type(result.setPlatformNumber) == "table"
            and result.setPlatformNumber[i] and result.setPlatformNumber[i][j] or nil
        if fns == nil then return original(i, j, left, n, station) end
        for _, fn in pairs(fns) do
            -- A module that computes with the number (n % 2, string.format("%d")) fails on a
            -- string: it gets its number back, and only its sign keeps the digit.
            if not pcall(fn, left, name, station) then fn(left, n, station) end
        end
    end
    return result
end

--- Is this model a platform-number sign? Every id seen in the relabelled mods says so in its name:
--- `*_perron_number*.mdl`, `*_sign_nr_l.mdl`, `platform_signs_nr.mdl`, `french_quay_numero_voie.mdl`.
--- Station-name signs and clocks never match, so their labels are never read.
function M.isNumberSign(modelId)
    if type(modelId) ~= "string" then return false end
    local id = string.lower(modelId)
    return string.find(id, "number", 1, true) ~= nil
        or string.find(id, "numero", 1, true) ~= nil
        or string.find(id, "_nr[_%.]") ~= nil
end

--- terminal-group index k (1-based, what the sign shows) -> "c:t" key.
local function keysByTerminalGroup(result)
    local out = {}
    if type(result.stations) ~= "table" then return out end
    for s, station in ipairs(result.stations) do
        if type(station) == "table" and type(station.terminals) == "table" then
            for p, groupIdx in ipairs(station.terminals) do
                if type(groupIdx) == "number" and out[groupIdx + 1] == nil then
                    out[groupIdx + 1] = keyOf(s - 1, p - 1)
                end
            end
        end
    end
    return out
end

--- Rewrite the platform-number labels of a finished result. Returns the count rewritten.
--- Exposed for the tests.
function M.relabelResult(result, names)
    if type(result) ~= "table" or names == nil or type(result.labelText) ~= "table"
        or type(result.models) ~= "table" then
        return 0
    end
    local keys = keysByTerminalGroup(result)
    local count = 0
    for modelIdx, labels in pairs(result.labelText) do
        local model = type(modelIdx) == "number" and result.models[modelIdx + 1] or nil
        if type(labels) == "table" and type(model) == "table" and M.isNumberSign(model.id) then
            for j, text in pairs(labels) do
                local k = type(text) == "string" and tonumber(text) or nil
                -- Only a plain "k": "1A", " 2" or "↑" are someone else's text.
                if k ~= nil and tostring(math.floor(k)) == text then
                    local name = keys[k] ~= nil and names[keys[k]] or nil
                    if name ~= nil then
                        labels[j] = name
                        count = count + 1
                    end
                end
            end
        end
    end
    return count
end

--- Run `M.relabelResult` once the construction's own hook has built its stations and labels.
local told = {}   -- resource half: one log line per station file and outcome

local function tellOnce(fileName, outcome, text)
    local key = tostring(fileName) .. "|" .. outcome
    if told[key] then return end
    told[key] = true
    debugPrint("[PlatformRenamer] signs: " .. tostring(fileName) .. ": " .. text)
end

function M.wrapHook(result, names, fileName, how)
    if type(result) ~= "table" or names == nil then return result end
    local original = result.terminateConstructionHook
    result.terminateConstructionHook = function(...)
        if type(original) == "function" then original(...) end
        local ok, countOrErr = pcall(M.relabelResult, result, names)
        if not ok then
            debugPrint("[PlatformRenamer] signs: relabelling failed: " .. tostring(countOrErr))
        elseif countOrErr > 0 then
            tellOnce(fileName, "relabel", how .. ", " .. tostring(countOrErr) .. " number label(s) renamed")
        else
            tellOnce(fileName, "none", how .. ", no number sign recognised: its signs keep their numbers"
                .. " (if it ever shows a wrong name, add it to EXCLUDED)")
        end
    end
    return result
end

--- `addModifier("loadConstruction", M.onLoadConstruction)` - the pattern of the cargo terminal
--- mods (`data.updateFn` replaced by a wrapper calling the original).
function M.onLoadConstruction(fileName, data)
    if type(data) ~= "table" or type(data.updateFn) ~= "function" or not M.isSupported(fileName, data.type) then
        return data
    end
    local originalUpdateFn = data.updateFn
    -- No line per wrapped file: with every rail and harbour station wrapped, that was dozens at each
    -- start. Each file says once which method it got, the first time it is built with names.
    data.updateFn = function(params)
        local result = originalUpdateFn(params)
        local names = namesOf(params)
        if names ~= nil then
            local parts = {}
            for k, v in pairs(names) do parts[#parts + 1] = k .. "=" .. v end
            debugPrint("[PlatformRenamer] signs: building a station with " .. table.concat(parts, ", "))
            if M.isRelabelled(fileName) then
                M.wrapHook(result, names, fileName, "relabelled (checked mod)")
            elseif type(result) == "table" and type(result.platformCallback) == "function" then
                tellOnce(fileName, "vanilla", "vanilla numbering, callback swapped")
                M.wrapResult(result, names)
            else
                M.wrapHook(result, names, fileName, "relabelled (best guess)")
            end
        end
        return result
    end
    return data
end

------------------------------------------------------------------------------------------------
-- ENGINE half: keep each construction's names in step with the stored ones
------------------------------------------------------------------------------------------------

local dirty = {}            -- groupKey -> true: rebuild that group's constructions soon
local allDirty = false      -- after a load: every named group
local ticks = 0
local lastEditTick = -1000
local lastFullPass = 0
local failures = {}         -- conId .. "|" .. signature -> failed upgrades
local lastCheckedCount = -1
local noted = {}            -- diagnostic lines already printed (each once per session)

local function note(key, text)
    if noted[key] then return end
    noted[key] = true
    debugPrint("[PlatformRenamer] signs: " .. text)
end

-- `debug` may be missing in the game's states: a plain handler, never `debug.traceback`.
local function onError(e) return tostring(e) end

function M.markDirty(groupKey)
    if groupKey ~= nil then dirty[tostring(groupKey)] = true end
    lastEditTick = ticks
end

function M.markAllDirty()
    allDirty = true
end

local function toArray(v)
    local out = {}
    if v == nil then return out end
    if type(v) == "table" then
        for i, item in ipairs(v) do out[i] = item end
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

local function indexOf(array, value)
    for i, item in ipairs(array) do
        if item == value then return i - 1 end
    end
    return nil
end

--- Deep copy of an engine table or userdata into plain Lua, without `seed` (the FTS rebuild does
--- the same: `arrayUtils.cloneDeepOmittingFields(con.params, {'seed'}, true)`).
local function plainCopy(v, depth)
    if type(v) ~= "table" and type(v) ~= "userdata" then return v end
    if depth > 20 then return nil end
    local out = {}
    local ok = pcall(function()
        for k, item in pairs(v) do
            if not (depth == 0 and k == "seed") then out[k] = plainCopy(item, depth + 1) end
        end
    end)
    if not ok then return nil end
    return out
end

local function signature(names)
    local keys = {}
    for k in pairs(names or {}) do keys[#keys + 1] = k end
    table.sort(keys)
    local parts = {}
    for _, k in ipairs(keys) do parts[#parts + 1] = k .. "=" .. names[k] end
    return table.concat(parts, "\n")
end

local function getComponent(entity, componentType)
    local ok, comp = pcall(function() return api.engine.getComponent(entity, componentType) end)
    if ok then return comp end
    return nil
end

--- The names one construction must carry: every station it holds, looked up in its group.
local function wantedFor(con, namesByGroup)
    local wanted = {}
    for c, stationEntity in ipairs(toArray(con.stations)) do
        local okGroup, groupEntity = pcall(function()
            return api.engine.system.stationGroupSystem.getStationGroup(stationEntity)
        end)
        local byPair = okGroup and groupEntity ~= nil and namesByGroup[tostring(groupEntity)] or nil
        if byPair ~= nil then
            local group = getComponent(groupEntity, api.type.ComponentType.STATION_GROUP)
            local stationIdx = group ~= nil and indexOf(toArray(group.stations), stationEntity) or nil
            if stationIdx ~= nil then
                for pairKey, name in pairs(byPair) do
                    local s, t = string.match(pairKey, "^(%-?%d+):(%-?%d+)$")
                    if s ~= nil and tonumber(s) == stationIdx then wanted[keyOf(c - 1, t)] = name end
                end
            end
        end
    end
    return wanted
end

--- The names a construction carries. Only `params.platformRenamer` is read and copied: the rest
--- of the params (huge on a Freestyle station) is never walked.
local function currentOf(con)
    local ok, raw = pcall(function() return con.params[M.PARAM_KEY] end)
    if not ok or raw == nil then return {} end
    return namesOf({ [M.PARAM_KEY] = plainCopy(raw, 1) }) or {}
end

--- Constructions refused by the engine, kept IN THE SAVEGAME (`state.signsBlocked`, conId as a
--- string -> "fileName: reason", plain strings only). A refused `game.interface.upgradeConstruction`
--- is not a plain Lua error: the engine first fails the assertion `!proposalData.errorState.critical`
--- (scripting/legacy/interface.cpp, BuildConstruction), writes a minidump, THEN throws "internal
--- error". No pcall prevents that dump, so a refused construction is never sent there again - not
--- this session, not after a reload. A station rebuilt in the station builder gets a new id and is
--- tried again.
---
--- No dry run first: `api.engine.util.proposal.makeProposalData` on the same change (remove + add,
--- `old2new[conId] = 0`) answered "Construction impossible" for EVERY station, a vanilla one in an
--- empty new game included, while upgradeConstruction rebuilds those fine (in game 2026-12-03,
--- 18:33 and 19:00). `api.cmd.make.buildProposal` evaluates the same proposal, so it is no way out.
local blocked = {}

--- Hand the persistent table in (engine half: `state.signsBlocked`). Exposed for the tests.
function M.setBlockedStore(store)
    if type(store) == "table" then blocked = store end
end

--- Rebuild one construction with `wanted` as its names. Returns true when the names stuck.
local function upgrade(conId, con, wanted)
    local params = plainCopy(con.params, 0)
    if type(params) ~= "table" then return false end
    params[M.PARAM_KEY] = next(wanted) ~= nil and wanted or nil

    local ok, newIdOrError = xpcall(function()
        collectgarbage() -- the FTS rebuild does the same before every upgradeConstruction
        return game.interface.upgradeConstruction(conId, con.fileName, params)
    end, onError)
    if not ok then
        -- The engine has already asserted (one dump): never again for this construction.
        local reason = tostring(newIdOrError):match("([^:]*)$") or "?"
        reason = reason:gsub("^%s+", ""):sub(1, 120)
        blocked[tostring(conId)] = tostring(con.fileName) .. ": " .. reason
        debugPrint("[PlatformRenamer] signs: upgrade of construction " .. tostring(conId) .. " ("
            .. tostring(con.fileName) .. ") refused by the engine (" .. tostring(newIdOrError)
            .. "): never retried, its signs keep their numbers (remembered in the save)")
        return false
    end
    local newId = type(newIdOrError) == "number" and newIdOrError > 0 and newIdOrError or conId
    local rebuilt = getComponent(newId, api.type.ComponentType.CONSTRUCTION)
    local stuck = rebuilt ~= nil and signature(currentOf(rebuilt)) == signature(wanted)
    local count = 0
    for _ in pairs(wanted) do count = count + 1 end
    debugPrint("[PlatformRenamer] signs: construction " .. tostring(conId) .. " -> "
        .. tostring(newId) .. " rebuilt with " .. tostring(count) .. " name(s)"
        .. (stuck and ", kept" or ", NOT kept by the engine"))
    return stuck
end

--- The construction of one station, or nil. Asked station by station
--- (`getConstructionEntityForStation`, the call the GUI half already uses), so the whole
--- station -> construction map is never built; the map stays as the fallback.
local stationMap = nil   -- only filled when the per-station call is missing or fails

local function constructionOfStation(stationEntity)
    local okOne, conId = pcall(function()
        return api.engine.system.streetConnectorSystem.getConstructionEntityForStation(stationEntity)
    end)
    if okOne then return conId end
    note("noperstation", "getConstructionEntityForStation failed (" .. tostring(conId) .. "): using the map")
    if stationMap == nil then
        local okMap, map = pcall(function()
            return api.engine.system.streetConnectorSystem.getStation2ConstructionMap()
        end)
        if not okMap or map == nil then
            note("nomap", "getStation2ConstructionMap failed: " .. tostring(map))
            return nil
        end
        stationMap = map
    end
    local okCon, fromMap = pcall(function() return stationMap[stationEntity] end)
    return okCon and fromMap or nil
end

--- The constructions of the given groups, as conId -> true.
local function constructionsOf(groupKeys)
    local out = {}
    stationMap = nil   -- a map is only good for one pass
    for groupKey in pairs(groupKeys) do
        local group = getComponent(tonumber(groupKey), api.type.ComponentType.STATION_GROUP)
        if group == nil then
            note("nogroup:" .. tostring(groupKey), "group " .. tostring(groupKey) .. " cannot be read")
        else
            for _, stationEntity in ipairs(toArray(group.stations)) do
                local conId = constructionOfStation(stationEntity)
                if type(conId) == "number" and conId > 0 then
                    out[conId] = true
                else
                    note("nocon:" .. tostring(stationEntity), "station " .. tostring(stationEntity) .. " of group "
                        .. tostring(groupKey) .. " has no construction (" .. type(conId) .. ")")
                end
            end
        end
    end
    stationMap = nil
    return out
end

local function oneLine(sig)
    return (sig:gsub("\n", ", "))
end

local function sync(groupKeys, namesByGroup)
    for conId in pairs(constructionsOf(groupKeys)) do
        local con = getComponent(conId, api.type.ComponentType.CONSTRUCTION)
        local fileName = con ~= nil and tostring(con.fileName) or "?"
        if con == nil or not M.isRebuildable(con.fileName) then
            note("skip:" .. tostring(conId), "construction " .. tostring(conId) .. " (" .. fileName
                .. ") " .. (con == nil and "cannot be read" or "excluded (EXCLUDED)") .. ": its signs keep their numbers")
        elseif blocked[tostring(conId)] ~= nil then
            note("blocked:" .. tostring(conId), "construction " .. tostring(conId) .. " left alone: refused before ("
                .. tostring(blocked[tostring(conId)]) .. ")")
        else
            local wanted = wantedFor(con, namesByGroup)
            local sig = signature(wanted)
            local current = signature(currentOf(con))
            note("con:" .. tostring(conId) .. "|" .. sig .. "|" .. current, "construction " .. tostring(conId)
                .. " (" .. fileName .. ") wants [" .. oneLine(sig) .. "], carries [" .. oneLine(current) .. "]")
            if sig ~= current then
                local failKey = tostring(conId) .. "|" .. sig
                if (failures[failKey] or 0) >= MAX_FAILED_UPGRADES then
                    note("gaveup:" .. failKey, "construction " .. tostring(conId) .. ": gave up after "
                        .. tostring(MAX_FAILED_UPGRADES) .. " rebuilds that did not keep the names")
                elseif upgrade(conId, con, wanted) then
                    failures[failKey] = nil
                else
                    failures[failKey] = (failures[failKey] or 0) + 1
                end
            end
        end
    end
end

--- Called from the engine half's `update`. `namesByGroup` is the stored state (group -> pair -> name).
function M.update(namesByGroup)
    ticks = ticks + 1
    local okGuard, ready = pcall(function()
        return api ~= nil and api.engine ~= nil and game ~= nil and game.interface ~= nil
            and game.interface.upgradeConstruction ~= nil
    end)
    if not (okGuard and ready) then
        note("guard", "no api.engine or game.interface.upgradeConstruction here (api=" .. type(api)
            .. ", game=" .. type(game) .. "): signs not synced")
        return
    end
    local groups = nil
    if allDirty or ticks - lastFullPass >= FULL_PASS_TICKS then
        allDirty = false
        lastFullPass = ticks
        groups = {}
        for groupKey in pairs(namesByGroup) do groups[groupKey] = true end
        for groupKey in pairs(dirty) do groups[groupKey] = true end
        dirty = {}
    elseif next(dirty) ~= nil and ticks - lastEditTick >= DEBOUNCE_TICKS then
        groups = dirty
        dirty = {}
    end
    if groups == nil or next(groups) == nil then return end
    local n = 0
    for _ in pairs(groups) do n = n + 1 end
    if n ~= lastCheckedCount then
        lastCheckedCount = n
        debugPrint("[PlatformRenamer] signs: checking " .. tostring(n) .. " group(s)")
    end
    local ok, err = xpcall(function() sync(groups, namesByGroup) end, onError)
    if not ok then debugPrint("[PlatformRenamer] signs: sync failed: " .. tostring(err)) end
end

return M
