--[[
platform_renamer_ui.lua - GUI half of Platform Renamer.

This half has NO window of its own. The user's instruction: renaming happens in the **Terminaux tab
of the vanilla station window**, which already lists the platforms, the lines serving them and the
waiting passengers per platform. That tab's content is a native component
(`StationGroupTerminalsComp`), so this file's job is:

  1. reach the vanilla window - the engine announces it, see NATIVE WINDOW INSPECTOR below,
  2. ask the engine half for the current names when a station window opens,
  3. **replace the platform number of every row with a rename field** - and the ENGINE decides how. It
     offers no way to swap a single cell (`UI::Table` registers `getItem`, `insertRow`, `addRow`,
     `deleteRows` and friends, and no setter: the names were read out of `TransportFever2.exe`), and a
     row it removes cannot be put back together out of its own cells. So the field is ADDED to a layout
     the row already has, the number stays where the game put it, and the row reads
     `[1] [Voie A · 0/79] [lignes]`. See THE INJECTION below,
  4. send an edit back when a player renames a platform there.

Runs in the GUI Lua state, so this is the only file in the mod that may touch `api.gui` and
`game.interface`.

Shape of the data
-----------------
A station group holds stations; a station holds terminals (platforms). A name is filed under the
engine's **0-based** (station, terminal) pair, exactly as the engine reports it, so nothing is
translated twice. The number the player knows a platform by is the FLAT count across the group (two
stations with 2 and 3 platforms number them 1,2 then 3,4,5) - the same walk the Timetables board
uses for its Gleis column.

Rules this file obeys, all of them learned the hard way in the Timetables port:
  * `setLayout` may be called ONCE per component: a second call is a fatal assert.
  * Never reuse a widget id - the engine keys callbacks by id.
  * `game.interface.*` only exists inside `guiUpdate`, so a widget callback only sets a flag and
    the work happens on the next `guiUpdate`.
  * The engine calls `load` and `save` over and over: do nothing there that is not idempotent.
]]

local ui = {}

local function call(fn, ...)
    -- A UI build that throws half-way leaves a half-built window and one log line as the only
    -- evidence, so every step that can throw is wrapped and reported.
    local ok, err = pcall(fn, ...)
    if not ok then
        debugPrint("[PlatformRenamer] ui error: " .. tostring(err))
    end
end

--- A read that never throws. The widget API is native, so a wrong guess must return nil - never
--- take the game down.
local function read(fn)
    local ok, value = pcall(fn)
    if not ok then return nil end
    return value
end

--- The mod's own translations (see the header of `platform_renamer_strings.lua` for why).
local okStrings, STRINGS = pcall(require, "platform_renamer_strings")
if not okStrings or type(STRINGS) ~= "table" then STRINGS = {} end

--- The game's language code ("fr", "en", "de"...), read once it answers. `api.util.getLanguage()` is
--- the call the Timetables port uses (`lang.code`); a "fr_FR"-style code is reduced to "fr".
--- 2026-12-03, in game: a French client got the English texts. `getLanguage()` answers with an ENGINE
--- object (a userdata), and the first version only read `.code` off a Lua TABLE - so it never read it
--- and fell back to "en" every time. `.code` is now read whatever the object is, as Timetables does.
local gameLanguage = nil
local languageReported = false
local function languageCode()
    if gameLanguage ~= nil then return gameLanguage end
    local ok, lang = pcall(function() return api.util.getLanguage() end)
    local code = nil
    if ok and lang ~= nil then
        if type(lang) == "string" then
            code = lang
        else
            local okCode, c = pcall(function() return lang.code end)
            if okCode and c ~= nil then code = tostring(c) end
        end
    end
    -- Once on the first call, and once more when a code is finally read (at most twice: a code found is
    -- cached and this function returns early from then on).
    if not languageReported or code ~= nil then
        languageReported = true
        debugPrint("[PlatformRenamer] ui: language '" .. tostring(code) .. "' (getLanguage answered a "
            .. (ok and type(lang) or ("error: " .. tostring(lang))) .. ")")
    end
    if type(code) ~= "string" or code == "" then return "en" end
    -- The FULL code is kept: zh_CN and zh_TW are two tables, and pt_BR is how the game names its
    -- Portuguese. `tr` falls back to the bare language when the full code has no table.
    gameLanguage = (string.gsub(code, "-", "_"))
    return gameLanguage
end

-- What a bare language code means when only regional tables exist.
local LANGUAGE_DEFAULTS = { zh = "zh_CN", pt = "pt_BR" }

--- This mod's table for the game's language: the exact code, then the bare language, then its default.
local function ownTable(lang)
    if STRINGS[lang] ~= nil then return STRINGS[lang] end
    local bare = string.match(lang, "^(%a+)")
    if bare ~= nil and STRINGS[bare] ~= nil then return STRINGS[bare] end
    local default = bare ~= nil and LANGUAGE_DEFAULTS[bare] or nil
    return default ~= nil and STRINGS[default] or nil
end

--- A localised string - NEVER the raw key while this mod ships a text for it.
---
--- Order: this mod's own table in the game's language; then the game's `_` (for a language the table
--- does not carry), accepted only if it actually translated; then this mod's English; then the key.
--- (In game 2026-12-01, trusting `_` alone put "PLATFORM_RENAMER_EDITOR_IDLE" on screen.)
local function tr(key)
    local lang = languageCode()
    local tbl = ownTable(lang)
    local own = tbl ~= nil and tbl[key] or nil
    if type(own) == "string" and own ~= "" then return own end
    local ok, text = pcall(_, key)
    if ok and type(text) == "string" and text ~= "" and text ~= key then return text end
    local en = STRINGS.en and STRINGS.en[key]
    if type(en) == "string" and en ~= "" then return en end
    return key
end

--- Call the first member name that exists, and report which one it was (nil when none does).
---
--- The reference was wrong about one of these in game: `CTextInputField:OnFocusChange` is not bound
--- under that name ("attempt to call method 'OnFocusChange' (a nil value)"), while the sibling
--- callbacks are written in lower case. A miss must cost one nicety, never the field, so the name is
--- tried rather than assumed.
local function hookMember(target, names, fn)
    for _, name in ipairs(names) do
        local member = nil
        if pcall(function() member = target[name] end) and member ~= nil then
            if pcall(function() return member(target, fn) end) then return name end
        end
    end
    return nil
end

--- Is there a GUI to talk to at all?
---
--- This module's `handleEvent` runs in the ENGINE state as well - the engine instantiates every game
--- script in both - and there `api.gui` does not exist. Verified in game 2026-10-16, where one
--- publish logged
---
---     platform_renamer_ui.lua:1069: attempt to index field 'gui' (a nil value)
---
--- from `refreshLabels`, whose first line reads `api.gui.util.check`. The GUI work simply does not
--- happen in that state.
local function hasGui()
    return api ~= nil and api.gui ~= nil
end

--- Does this object carry that member? A native widget answers a member it does not have with an
--- error, so the question is asked this way - never by calling it and hoping.
local function memberOf(target, name)
    if target == nil then return nil end
    local ok, member = pcall(function() return target[name] end)
    if ok and member ~= nil then return member end
    return nil
end

-- Last names received from the engine half, and the revision they came with.
local names = {}
local namesRevision = -1
local namesCount = 0

-- Edits made since the last flush, keyed the same way the engine keys them.
local pendingEdits = {}
local pendingCount = 0

-- Window state (see the NATIVE WINDOW INSPECTOR section). `guiHandleEvent` only records; the
-- reading and the querying happen in `guiUpdate`, where `game.interface.*` is documented to exist.
local announcedWindowId = nil   -- the widget id the engine announced for a clicked entity
local announcedEntity = nil     -- the entity id parsed out of it
local windowFrame = 0           -- frames since the announcement
local windowLook = 0            -- how many dumps this window already had
local namesWanted = false       -- set by the inspector, served from guiUpdate
local labelsDirty = false       -- new names arrived; re-sync the fields on the next pass
local servedRequests = 0        -- how many name requests were actually sent
local eventSeen = {}            -- event name -> times logged

-- The engine announces a window BEFORE its content is attached. Verified in game 2026-10-16: at
-- frame 30 the Terminaux table was still empty, at frame 120 it held its 9 rows of 3 cells. So the
-- window is looked at twice, and only the late look has rows to work with.
local WINDOW_LOOK_AT = { 30, 120 }

-- A `Table` like that one belongs to the engine and is rebuilt when the station's data changes, which
-- would take the fields with it. This is the maintenance pass that puts them back, in frames.
local WINDOW_MAINTAIN_EVERY = 240
-- The editable numbers are re-checked more often: an engine rebuild of the table resets its texts.
local NUMBERS_REFRESH_EVERY = 60

-- Flip to true to write the whole widget tree of the window to `crash_dump\stdout.txt`. Kept because
-- it is the only tool that can re-read the window after an engine update, and it costs one `if`.
local DEBUG_DUMP = false

-- The caption of the station window's Terminaux tab in EVERY language of the game - the translation
-- of its "Terminals" string, read out of res/strings/<lang>/LC_MESSAGES/*.mo of the install
-- (2026-12-07). The tab INDEX is found by this caption rather than assumed. Until then only
-- "Terminaux"/"Terminals" were listed, so a Spanish, Italian, Polish, Russian, Japanese, Korean or
-- Chinese client never got the editor at all. ("Terminal", Italian, also matches inside the others.)
local TERMINALS_TAB_TEXTS = {
    "Terminals",   -- en de nl
    "Terminaux",   -- fr
    "Terminales",  -- es
    "Terminal",    -- it
    "Terminale",   -- pl
    "Terminais",   -- pt_BR
    "Терминалы",   -- ru
    "ターミナル",  -- ja
    "터미널",      -- ko
    "航站楼",      -- zh_CN
    "航廈",        -- zh_TW
}

-- Six characters, as the engine half keeps (platform_renamer.lua): the field refuses the seventh, so
-- what the player types is what is stored - no silent cut after Enter.
local MAX_NAME_LENGTH = 6

-- THE WIDTH OF THE NAME COLUMN, in pixels, pinned on every widget we add.
--
-- Without it the engine's layout gives our column no space of its own and draws it over the next one:
-- the client saw exactly that on 2026-11-08 - "la cellule [Voie A] n'est pas alignée comme toutes les
-- autres et n'a pas assez d'espace, se superposant sous [lignes]". Neither a table column nor a box
-- layout measures a string (there is no text measurement in the API), so the width has to be stated.
local NAME_COLUMN_WIDTH = 110

-- COLUMN WIDTHS BELONG TO THE TABLE, NOT TO A CELL (found in the binary, 2026-11-08).
--
-- Reversing `UI::Table`'s Lua registration (the sol2 table in FUN_1418fe1c0) lists the real members:
-- `getColWidth`, `setColWidth`, **`setColWeight`**, **`setMinColWidth`**, **`setMaxColWidth`**, `getItem`,
-- `insertRow`, `addRow`, `deleteRows`... A per-CELL `setMaximumSize` is ignored by the row layout, which
-- is why every previous attempt changed nothing. The width of a column is a property of the TABLE, and
-- the engine's own table object is in our hands (`grid`).
--
-- Layout of that table, measured: col 0 = platform number, col 1 = capacity, col 2 = lines. Our box
-- lives inside col 1, so the aim is: give col 1 more room, take it from col 2.
local TUNE_ENGINE_COLUMNS = true
local CAPACITY_COL_MIN_WIDTH = 150   -- col 1: where our name sits
local LINES_COL_MAX_WIDTH = 70       -- col 2: badge + "Ligne N"

-- WRITE THE NAME INTO THE ENGINE'S OWN CELL - ANSWERED, AND IT DOES NOT WORK.
--
-- Measured in game on 2026-11-08: after `setText("1 (Voie A)")` the cell still reported
-- `rect=1531,187 10x17`. The column does NOT widen to fit, so the text is clipped in 10 pixels. The path
-- is kept (and off) as the record of a measured dead end, not as an option.
local WRITE_INTO_ENGINE_CELL = false

-- Every widget this mod creates carries an id with this prefix. Native widgets have NO id at all
-- (`getId()` comes back empty for them), which is exactly how a cell that was already injected is
-- recognised on the next pass - so the injection is idempotent and can re-run as often as it likes.
local MY_ID_PREFIX = "PlatformRenamer."

-- Columns of the Terminaux table, used only if the table refuses to say. Verified in game: 3.
local CELLS_FALLBACK = 3

-- THE SHAPE OF `insertRow`, and it is no longer a guess. In game 2026-10-16 the engine answered the
-- two guessed calls with its own signature:
--
--     bad argument into
--     'void(UI::Table*, int, sol::as_table_t<std::vector<UI::CComponent*>>, bool)'
--
-- so the call is `insertRow(index, cells, emit)`: the INDEX FIRST, then the row of components, then a
-- MANDATORY boolean - the same shape as `CTextInputField:setText(string, bool)`, and a call that
-- leaves it out answers "stack index 4, expected boolean, received no value". `false` emits nothing,
-- which is what a row built behind the player's back wants. (Declared up here on purpose: a `local`
-- in Lua only reaches forward, and the probe is defined before the helper.)
local INSERT_ROW_EMIT = false

-- WHAT THE BINARY SAYS ABOUT REPLACING A CELL, read out of `TransportFever2.exe` on 2026-10-16.
--
-- Next to the `Table` usertype registration (`RegisterUsertypesGui1`) the executable carries the
-- method names sol2 registered, in source order, and the `Table` block is exactly:
--
--     getItem | getRowHeight | getColWidth | getNumRows | getNumCols | setColWeight |
--     setMaxColWidth | setMinColWidth | setColWidth | setOrder | setNumCols |
--     deleteRows | deleteAll | insertRow | addRow | setHeader
--
-- So `Table:getItem(row, col)` EXISTS - which is how a published mod reads cells
-- (`Better Finance Overview_1/res/scripts/pm_finance/gui/button.lua:27`) even though the reference
-- never lists it - and there is NO cell setter: the single `setItem` in the binary is the inside of
-- `setItemPosition`. `setCell`, `setComponent` and `setWidget` do not occur at all.
--
-- Together with what the engine does to a removed row (`deleteRows` refuses to give its cells back,
-- and a row cannot be put together again out of them - in game, twice), that settles the design: **a
-- cell is never replaced**. The field is ADDED to a layout the engine already has, and the number is
-- HIDDEN rather than destroyed - `setVisible(false, false)` is reversible and the widget stays alive.

--- Where a field goes when the row itself cannot be rearranged: the row's own second cell when it is
--- (or owns) a layout, otherwise the Terminaux page's layout, which probe v9 proved accepts `addItem`.
local PLACE_ROW_CELL = "the row's own cell (same row, where the number was)"
local PLACE_PAGE = "the Terminaux page layout (under the table)"

-- true = the probe puts a removed row BACK into a `Table` of the mod's own. That is the one call
-- that makes the engine assert (`MemoryManager::Remove`: "Item is still owned by UI code") and write a
-- crash dump - in game, twice, on 2026-10-16 - and the binary has already answered the question it was
-- asked (`UI::Table` registers no cell setter, and a removed row does not come back). So it is OFF by
-- default and kept for re-verifying on another build. Everything else the probe does - the member
-- dump, the `getItem(row, col)` reach, the half-open `deleteRows`, the `insertRow` shape and the forced
-- collection - still runs, costs nothing, and asserts nothing.
local PROBE_PUT_BACK_A_ROW = false

-- THE NUMBER STAYS WHERE THE GAME PUT IT (user's choice, 2026-11-08, after the hidden-cell attempt left
-- an empty slot). The row must read
--
--     [ 1 ] [ Voie A ] [ 0/79 ] [ lignes ]
--
-- - the engine's number cell is never hidden, and the name takes its OWN place between the number and
-- the capacity (see `placeCell`, which asks the row's layout for index 0). Hiding the number was tried
-- on 2026-11-08 and rejected: the number cell is a leaf TextView, so hiding it reserves no width and
-- the row showed a hole.
local HIDE_THE_NUMBER_CELL = false

-- The label is what the player reads and a click turns it into the input field. Always closed, because
-- the number is on screen: an always-open field would sit next to a number that already identifies the
-- platform.
local FIELD_ALWAYS_OPEN = false

local idSeq = 0

-- The rename fields currently injected, so a publish can re-sync their labels.
local injected = {}

-- Cells taken out of the vanilla table and replaced, kept ALIVE and never touched again.
-- The engine created them and may still hold them, so destroying one could leave the engine with a
-- dangling pointer; a few retained pointers cost nothing next to a crash. The alternative the API
-- documents (`removeItem` then `util.destroyLater`) is deliberately NOT used here.
local shelvedCells = {}
local shelvedCount = 0

-- EVERY widget this mod creates, held for the life of the game.
--
-- The engine's own reference says why: a layout item "is never owned by lua, and is just referenced by
-- it", and the layout methods that take one "give ownership to the layout". Once that has happened,
-- letting Lua collect the userdata is not a leak to tidy up - in game 2026-10-16 it produced
--
--     Lib/UI/MemoryManager.h:28:
--     MemoryManager::Remove<class UI::CComponent>(UI::CComponent *):
--     Assertion `it != m_data.end() && "Item is still owned by UI code."' failed.
--
-- in the middle of the row probe: the probe built cells, handed them to a `Table`, and nothing in Lua
-- held them any more - so the next collection tried to free widgets the UI code owns. So every widget
-- this mod builds goes in here and NOTHING ever takes it out. A few retained pointers cost nothing
-- next to an engine assert. Anything the engine can destroy (a window closing takes its widgets with
-- it) is checked with its own lifetime checker before being touched - see `api.gui.util.check`.
local keptWidgets = {}
local keptCount = 0

--- Hold on to a widget for good. Returns it, so it can be wrapped around a creation call.
local function keep(widget)
    if widget == nil then return nil end
    keptCount = keptCount + 1
    keptWidgets[keptCount] = widget
    return widget
end

local askedThisWindow = false   -- the name query is fired once per opened window
local windowAttempts = 0        -- looks actually spent on the announced window
local focusHookReported = false -- the missing focus callback is reported once, not once per cell
local rowOwnerReported = false  -- which widget answered the row API is reported once
local probeDone = false         -- the row API is probed once per session, not once per window
local engineTextProbeDone = false -- whether the ENGINE's number TextView takes setText is asked once
local syncReported = {}         -- last text written per (station:terminal), to log only real changes
local placementKind = nil        -- where the fields ended up, reported once (see `placeCell`)
local geometryLooks = 0         -- measured passes: repeated looks show whether a cap actually took
local cellWriteReported = false  -- the in-cell `setText` attempt, measured once per session
local shrinkReported = false     -- the engine-cell width cap, measured once per session
local focusQueryReported = false -- the `hasFocus` answer is reported once
local rowApiProven = nil        -- true / false / nil (could not be set up) - see proveRowSwap
local cellSetterName = nil      -- the undocumented CELL setter, when this build has one (see probeCellSetter)
local gcReported = false        -- a forced collection is reported once, not on every pass
local insertRowFailuresLogged = 0 -- a few `insertRow` refusals are logged, with their own error text
local testRowAdded = false      -- the demonstrator row is appended once per window

--- A widget id nothing else can hold. The engine keys callbacks by id, so an id is never reused.
local function nextId(prefix)
    idSeq = idSeq + 1
    return MY_ID_PREFIX .. prefix .. "." .. tostring(idSeq)
end

------------------------------------------------------------
-- ENGINE READERS (the GUI state has full engine read access)
------------------------------------------------------------

-- Engine "vectors" are userdata: `#` on them is unreliable, so they are copied to plain arrays.
-- The game's own init patches table.unpack to walk them the same way.
local function toArray(v)
    local out = {}
    if v == nil then return out end
    if type(v) == "table" then
        local n = 0
        for i, item in ipairs(v) do
            out[i] = item
            n = i
        end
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

local function entityName(entity)
    if entity == nil then return nil end
    local ok, comp = pcall(api.engine.getComponent, entity, api.type.ComponentType.NAME)
    local name = (ok and comp ~= nil) and comp.name or nil
    if name == nil or name == "" then return nil end
    return name
end

-- Facts kept for the Terminaux-tab step, all of them hard-won:
--   * a group's stations come from `STATION_GROUP.stations[]`, because the engine's (station,
--     terminal) pair is a POSITION in that array - every stored name is filed under it. An
--     enumeration order is never good enough to index names by.
--   * every entity of a type on the map: `game.interface.getEntities({radius = 1e10}, {type = T})`
--     (`Radius must be a big FINITE number`: `math.huge` is documented as "not working" in
--     Advanced Statistics' `line.lua:10`; the shipped helper is `Auto-Rename Vehicles`'
--     `entity_util.lua:7`). That call is what found the 48 station groups of the test save.

--- The stored name of a platform, from the engine's last published copy. This is the lookup the
--- Terminaux tab will need: the tab already shows the platform number and its lines, and all that
--- is missing from it is the name filed under the engine's own (station, terminal) pair.
local function nameOf(groupEntity, stationIdx, terminalIdx)
    local byStation = names[tostring(groupEntity)]
    if byStation == nil then return nil end
    return byStation[tostring(stationIdx) .. ":" .. tostring(terminalIdx)]
end

--- The same write as `nameOf`, but into the UI's own copy, so a name the player just typed shows
--- IMMEDIATELY instead of after the engine's publish has made the round trip. `refreshLabels`
--- overwrites it with whatever the engine half says next, so a rejected or trimmed name corrects
--- itself.
local function rememberName(groupEntity, stationIdx, terminalIdx, name)
    local groupKey = tostring(groupEntity)
    local key = tostring(stationIdx) .. ":" .. tostring(terminalIdx)
    if name == nil then
        local byStation = names[groupKey]
        if byStation ~= nil then
            byStation[key] = nil
            if next(byStation) == nil then names[groupKey] = nil end
        end
        return
    end
    local byStation = names[groupKey]
    if byStation == nil then
        byStation = {}
        names[groupKey] = byStation
    end
    byStation[key] = name
end

--- What the PLAYER reads in our label: the name alone (the number is in the engine's own cell).
---
--- An unnamed platform shows a PLACEHOLDER, never an empty string (2026-11-17): an empty `TextView`
--- is laid out at 0 px wide, so there was literally nothing to click on a platform without a name -
--- the field could never be opened, and since every platform starts unnamed, the mod was unusable.
local function displayName(name)
    if name == nil or name == "" then return tr("PLATFORM_RENAMER_UNNAMED") end
    return name
end

------------------------------------------------------------
-- SENDING (queued, flushed from guiUpdate)
------------------------------------------------------------

--- Queue a name for one platform. The engine half stores it and publishes the result.
---
--- Called by the rename field once it is injected into the vanilla Terminaux tab: a widget callback
--- must not fire a script event itself, so it queues and `flushEdits` sends it from `guiUpdate`.
local function queueEdit(groupEntity, stationIdx, terminalIdx, name)
    local key = tostring(groupEntity) .. ":" .. tostring(stationIdx) .. ":" .. tostring(terminalIdx)
    if pendingEdits[key] == nil then pendingCount = pendingCount + 1 end
    pendingEdits[key] = {
        group = groupEntity,
        station = stationIdx,
        terminal = terminalIdx,
        name = name,
    }
end

local function flushEdits()
    if pendingCount == 0 then return end
    local batch, n = {}, 0
    for key, edit in pairs(pendingEdits) do
        pendingEdits[key] = nil
        n = n + 1
        batch[n] = edit
    end
    pendingCount = 0
    -- A widget callback must not fire a script event; here it is legal (guiUpdate).
    --
    -- VERIFIED shape, 3 arguments - `game.interface.sendScriptEvent(A, B, C)` reaches the engine's
    -- `handleEvent(src, id = A, name = B, param = C)`. It is NOT the 4-argument shape of
    -- `api.cmd.make.sendScriptEvent` (see the engine module).
    for _, edit in ipairs(batch) do
        call(function()
            game.interface.sendScriptEvent("PlatformRenamerEdit", "setPlatformName", edit)
        end)
    end
end

--- Ask the engine half for the names.
---
--- Deliberately NOT called from `load`: the engine calls `load` on both halves hundreds of times
--- while a save loads, so a query there becomes a query storm (each reply is a publish, and every
--- publish was answered by another query). It is called when a station window opens instead, which
--- is the moment the names are wanted.
local function requestNames()
    call(function()
        game.interface.sendScriptEvent("PlatformRenamerQuery", "query", {})
    end)
end

------------------------------------------------------------
-- NATIVE WINDOW INSPECTOR (evidence for the injection step)
------------------------------------------------------------
--
-- How the vanilla per-entity window is addressed. This is no longer a guess: four published mods use
-- the same two facts and one of them prints the raw pairs.
--
--   1. The engine announces the widgets it adds to the live UI through a GUI event, and a game
--      script receives those in `guiHandleEvent(id, name, param)` - a hook distinct from
--      `handleEvent`, which carries the MOD event channel. `ResizeFever_1` is exactly one
--      `guiHandleEvent`; `Advanced Town Builder` and `Advanced Statistics` do their window surgery
--      from the same shape; `GARE Freestyle train station` logs the pairs verbatim:
--          -- id =  temp.view.entity_28693   name =  idAdded
--      So a clicked entity's window is `temp.view.entity_<entityId>`, and `idAdded` is the moment it
--      appears. `ResizeFever_1` uses that id to resize STATION windows, which is the proof needed
--      here.
--
--   2. `api.gui.util.getById(id)` on that id returns the Window, and `Advanced Town Builder` reads
--      `window:getContent()`, which IS a TabWidget for the town window: `getNumTabs()`, `getTab(i)`,
--      `getIndicator(i):getText()`, with 0-based tabs. The dump below either confirms that shape for
--      the station window or shows what is really there.
--
-- The root walking this replaces (`menu`, `menu.layers`, `menuUI`, `ingameMenu`, `gameInfo`) was
-- built on the belief that widget ids form a hierarchy. The first in-game run disproved it - ids are
-- flat names, so the station window cannot be reached by descending from anything. And the id that
-- looks right, `menu.layers.stationWindow`, is the "Filtre de stations" MAP LAYER panel (title
-- verified in game, listed with the other map layers in `style_sheet/data-layers.lua`), not the
-- window the player opens by clicking a station.
--
-- The tab content is a NATIVE component either way: `StationGroupTerminalsComp`, styled in
-- `style_sheet/game-windows.lua:299-307` (`::LinesComp BoxLayout`, `::TextView`, `::OverloadedIcon`).
-- No Lua builds it and it has no id in any style sheet, which is why it is reached through its
-- window.

local function isEntityWindowId(id)
    return type(id) == "string" and string.match(id, "^temp%.view%.entity_%d+$") ~= nil
end

local function entityOfWindowId(id)
    return tonumber(string.match(tostring(id), "(%d+)$"))
end

local function isTerminalsLabel(value)
    if value == nil then return false end
    local s = tostring(value)
    for _, target in ipairs(TERMINALS_TAB_TEXTS) do
        -- Plain (non-pattern) find: a tab label can be part of a longer caption.
        if string.find(s, target, 1, true) ~= nil then return true end
    end
    return false
end

local function widgetId(item)
    local ok, id = pcall(function() return item:getId() end)
    return ok and id or nil
end

local function widgetName(item)
    local ok, n = pcall(function() return item:getName() end)
    return ok and n or nil
end

local function widgetText(item)
    local ok, t = pcall(function() return item:getText() end)
    return ok and t or nil
end

--- The caption of tab `i`: the tab strip indicator when the widget has one, else the tab's own text.
local function tabLabel(tabs, i)
    local okInd, ind = pcall(function() return tabs:getIndicator(i) end)
    if okInd and ind ~= nil then
        local okText, text = pcall(function() return ind:getText() end)
        if okText and text ~= nil and text ~= "" then return tostring(text) end
    end
    local okTab, tab = pcall(function() return tabs:getTab(i) end)
    if okTab and tab ~= nil then
        local okText, text = pcall(function() return tab:getText() end)
        if okText and text ~= nil and text ~= "" then return tostring(text) end
    end
    return "?"
end

--- The tabs of a `TabWidget` as a list of `{ index, label, widget }`, or nil when the widget is not
--- one. Native windows hold their tabs OUTSIDE the layout, so asking by index is the only way in -
--- and it is the documented one: `Advanced Town Builder` reads a town window with `getNumTabs()` and
--- `getTab(4):getLayout():getItem(1)`, and `getIndicator(i):getText()` carries the caption.
local function tabsOf(item)
    if item == nil then return nil end
    local okCount, count = pcall(function() return item:getNumTabs() end)
    if not okCount or type(count) ~= "number" or count < 1 then return nil end
    local out = {}
    for i = 0, math.min(count, 12) - 1 do
        local okTab, tab = pcall(function() return item:getTab(i) end)
        out[#out + 1] = { index = i, label = tabLabel(item, i), widget = okTab and tab or nil }
    end
    return out
end

--- How a widget is named in a log line and in a path: id first, then class name, then its caption.
--- Verified in game 2026-10-16: the entity window's own children report an EMPTY id with a class name
--- (`Window`, `Window::Content`, `ScrollArea`) or nothing at all, so all three fallbacks matter.
local function widgetLabel(item)
    local id = widgetId(item)
    if type(id) == "string" and id ~= "" then return id end
    local name = widgetName(item)
    if type(name) == "string" and name ~= "" then return name end
    local text = widgetText(item)
    if type(text) == "string" and text ~= "" then return "text=" .. text end
    return "?"
end

------------------------------------------------------------
-- The walkers
------------------------------------------------------------

--- The widget's real C++ class, from `getmetatable(x).__name`. CommonAPI2 relies on exactly this to
--- tell a widget from a bare layout
--- (`sol.UI::CBoxLayout*` / `sol.UI::CFloatingLayout*`, `tpfui.lua:1634`), and it is a better handle
--- than `getName()`: the first in-game dump showed `getName()` returning an EMPTY string for the
--- opaque component that holds the station window's body.
local function widgetClass(item)
    local ok, mt = pcall(getmetatable, item)
    if not ok or type(mt) ~= "table" or mt.__name == nil then return nil end
    return tostring(mt.__name)
end

--- The layout of a widget - and the trap that hid the station window's body for four runs.
---
--- `getContent()` and a layout item can return a widget whose real class IS a layout
--- (`sol.UI::CBoxLayout*`, `sol.UI::CFloatingLayout*`), and asking one of those for `getLayout()`
--- fails: it does not HAVE a layout, it IS the layout. The item count then came back as "?" and the
--- whole branch read as empty. CommonAPI2 hits the same thing and handles it exactly this way before
--- calling `getNumItems` (`tpfui.lua:1634`, `sol.UI::CBoxLayout*` / `sol.UI::CFloatingLayout*`).
local function asLayout(item)
    if item == nil then return nil end
    local okLayout, layout = pcall(function() return item:getLayout() end)
    if okLayout and layout ~= nil then return layout end
    local name = widgetClass(item)
    if name == "sol.UI::CBoxLayout*" or name == "sol.UI::CFloatingLayout*" then return item end
    return nil
end

--- What a widget's layout says about itself: its class name and how many items it holds. Both are
--- reported as "?" when the call is refused - and that refusal is itself the answer.
local function layoutInfo(item)
    local layout = asLayout(item)
    if layout == nil then return nil, nil, nil end
    local okName, name = pcall(function() return layout:getName() end)
    local okCount, count = pcall(function() return layout:getNumItems() end)
    return layout, (okName and name or nil), (okCount and tonumber(count) or nil)
end

-- Direct children: the content component, the layout items, AND the tabs. `getItem` is 0-BASED -
-- proven in game 2026-10-16 by the first dump of the entity window, where index 0 came back as the
-- first child and `Window::Title-bar`, `Window::Content`, `Window::Layout::Space` named the rest.
--
-- The tabs matter: a native window keeps them OUT of its layout, so a walk that only follows
-- `getContent()` and `getLayout()` can never see the tab strip. Following `getTab(i)` as well is what
-- makes the Terminaux content reachable at all.
local function widgetChildren(item)
    local out = {}
    if item == nil then return out end
    local okC, content = pcall(function() return item:getContent() end)
    if okC and content ~= nil and content ~= item then out[#out + 1] = content end

    -- `asLayout`, not `getLayout`: a content or an item that IS a layout (CBoxLayout/CFloatingLayout)
    -- must be readable as a container, or its items are invisible (the bug that hid Window::Content).
    local layout, _, itemCount = layoutInfo(item)
    if layout ~= nil then
        local limit = itemCount or 40
        for i = 1, math.min(limit, 60) do
            local okItem, child = pcall(function() return layout:getItem(i - 1) end)
            if not okItem or child == nil then
                if itemCount == nil then break end
            elseif child ~= item then
                out[#out + 1] = child
            end
        end
    end

    for _, tab in ipairs(tabsOf(item) or {}) do
        if tab.widget ~= nil and tab.widget ~= item then out[#out + 1] = tab.widget end
    end
    return out
end

-- The dump is written so that no line can be misread. The FIRST in-game run proved why that
-- matters: `widgetChildren` merges a widget's content with its layout's items, which turned
-- "ScrollArea under Window::Title-bar" into something that looks like the truth and is not - the
-- relation was simply not stated. Here every line says which relation it came from.
local function dumpNative(item, depth, maxDepth, budget, relation)
    if item == nil or depth > maxDepth or budget.left <= 0 then return end
    if budget.seen == nil then budget.seen = {} end
    local key = tostring(item)
    if budget.seen[key] then return end
    budget.seen[key] = true
    budget.left = budget.left - 1

    local layout, layoutName, itemCount = layoutInfo(item)
    debugPrint("[PlatformRenamer] native " .. string.rep("  ", depth)
        .. (relation ~= nil and (relation .. " ") or "")
        .. "| " .. type(item)
        .. " id=" .. tostring(widgetId(item) or "?")
        .. " name=" .. tostring(widgetName(item) or "?")
        .. " class=" .. tostring(widgetClass(item) or "-")
        .. " text=" .. tostring(widgetText(item) or "?")
        .. " layout=" .. tostring((layoutName ~= nil and layoutName ~= "") and layoutName or "-")
        .. " items=" .. tostring(itemCount or "?"))

    -- A tab strip is named on its own line: it is the one shape that decides where the injection goes,
    -- and its labels are the only language-independent way to recognise the tab.
    local tabs = tabsOf(item)
    if tabs ~= nil then
        local labels = {}
        for _, tab in ipairs(tabs) do
            labels[#labels + 1] = tostring(tab.index) .. "='" .. tostring(tab.label) .. "'"
        end
        debugPrint("[PlatformRenamer] native " .. string.rep("  ", depth + 1)
            .. "tabs (" .. tostring(#tabs) .. "): " .. table.concat(labels, ", "))
    end

    local okContent, content = pcall(function() return item:getContent() end)
    if okContent and content ~= nil and content ~= item then
        dumpNative(content, depth + 1, maxDepth, budget, "content:")
    end

    if layout ~= nil then
        -- A native layout may refuse to count its items. In that case the items are still there, so
        -- the scan simply walks until `getItem` returns nil: a refusal must not hide a whole branch.
        local limit = itemCount or 40
        for i = 1, math.min(limit, 60) do
            local okItem, child = pcall(function() return layout:getItem(i - 1) end)
            if not okItem or child == nil then
                if itemCount == nil then break end
            else
                dumpNative(child, depth + 1, maxDepth, budget, "item[" .. tostring(i - 1) .. "]:")
            end
        end
    end

    for _, tab in ipairs(tabs or {}) do
        if tab.widget ~= nil then
            dumpNative(tab.widget, depth + 1, maxDepth, budget,
                "tab[" .. tostring(tab.index) .. "]:")
        end
    end
end

------------------------------------------------------------
-- THE INJECTION
------------------------------------------------------------
--
-- What is really under the window (verified in game 2026-10-16, probe v9):
--
--   Window -> CBoxLayout -> TabWidget   tabs 0='Apercu' 1='Terminaux' 2='Graphiques'
--                            |          item[1] = the pages (CFloatingLayout)
--                            +-- page 1 = StationGroupTerminalsComp
--                                  -> Table -> ScrollArea -> content `Table::Content`
--                                     -> ONE LAYOUT HOLDING EVERY CELL: 27 items = 9 rows x 3
--
-- Every row is a platform: [TextView "7"] [passengers + OverloadedIcon] [LinesComp], so the FIRST
-- cell of a row is the platform number - the cell the rename field stands in for.
--
-- The engine decides what may be changed here, and it said so twice. In game (2026-10-16):
--
--     Lib/UI/TableLayout.cpp:281: UI::TableLayout::RemoveItem(UI::ILayoutItem *):
--     Assertion `false && "Can only remove items row-wise"' failed.
--
-- so the layout will not give up ONE cell; and then, when a whole ROW was taken out and put back with
-- its own cells:
--
--     Lib/UI/MemoryManager.h:28: MemoryManager::Remove<class UI::CComponent>(UI::CComponent *):
--     Assertion `it != m_data.end() && "Item is still owned by UI code."' failed.
--
-- so a removed row does not come back either. The binary closes the question: `UI::Table` registers
-- exactly `getItem`, `getRowHeight`, `getColWidth`, `getNumRows`, `getNumCols`, `setColWeight`,
-- `setMaxColWidth`, `setMinColWidth`, `setColWidth`, `setOrder`, `setNumCols`, `deleteRows`,
-- `deleteAll`, `insertRow`, `addRow`, `setHeader` - **there is no cell setter** (the one `setItem` in
-- the executable is the inside of `setItemPosition`). Read out of `TransportFever2.exe`, 2026-10-16.
--
-- So a cell is never replaced. What is left is what the engine has never refused: ADDING a widget to a
-- layout that already exists (`addItem`), and HIDING the number instead of destroying it
-- (`setVisible(false, false)` - reversible, and the widget stays alive). `placeCell` tries the row's
-- own second cell first, so the field lands on the row it belongs to, and the page layout second.
--
-- The row round trip is still in this file, behind `proveRowSwap` (it would put the field exactly
-- where the number was), but on this build the probe answers no, and nothing of the engine's table is
-- ever touched row-wise. Two more rules, both from the documented API:
--
--   * Everything the engine hands over or we hand it is kept ALIVE and never released. See
--     `keptWidgets`: a widget the UI owns must not be collected by Lua, or the engine asserts (it did)
--     and the process dumps.
--   * Nothing is ever rebuilt and `setLayout` is never called on an engine widget. Our field is one
--     component we create, with one layout we set exactly once; the two widgets inside it are switched
--     with `setVisible`.

--- The first widget under `item` whose real C++ class is `wanted`, or nil. Bounded on every axis:
--- the widget API is native, so a walk that cannot stop is a frozen client.
local function findByClass(item, wanted, depth, maxDepth, budget)
    if item == nil or depth > maxDepth or budget.left <= 0 then return nil end
    budget.left = budget.left - 1
    -- OUR widgets are never what a search for the ENGINE's widgets wants: our own Terminaux table and
    -- the one-column hosts are `Table`s too, and the replacement sits ABOVE the vanilla table.
    local id = widgetId(item)
    if type(id) == "string" and string.sub(id, 1, #MY_ID_PREFIX) == MY_ID_PREFIX then return nil end
    if widgetClass(item) == wanted then return item end
    for _, child in ipairs(widgetChildren(item)) do
        local found = findByClass(child, wanted, depth + 1, maxDepth, budget)
        if found ~= nil then return found end
    end
    return nil
end

--- The Terminaux page of a station window, with the index of its tab.
--- The index is read off the tab's own CAPTION and never assumed, so a French client and an English
--- one land on the same tab.
local function terminalsPage(window)
    local tabWidget = findByClass(window, "sol.UI::TabWidget*", 0, 8, { left = 400 })
    if tabWidget == nil then return nil, nil end
    for _, tab in ipairs(tabsOf(tabWidget) or {}) do
        if isTerminalsLabel(tab.label) then return tab.widget, tab.index end
    end
    return nil, nil
end

--- The layout that holds the table's cells, the number of cells a row has, and the widget the ROW API
--- must be called on - in that order.
---
--- `Table::Content` is one item per CELL (verified in game: 27 items for 9 rows of 3), and it is the
--- layout that refused to give one cell up. The row API lives on a `Table`, so the owner is looked for
--- on the scroll area's content first, then on the layout itself, then on the table the page owns -
--- and which one answered is logged once, because that is the only way to learn how the engine nested
--- the tables here without a second guess.
---
--- The column count is asked of the ROW OWNER, never of the outer table: it is how many cells a row
--- must have, and reading it off the wrong table would step the rows by the wrong stride.
local function terminalsGrid(page)
    local tableWidget = findByClass(page, "sol.UI::Table*", 0, 6, { left = 200 })
    if tableWidget == nil then return nil, nil, nil end
    local scroll = findByClass(tableWidget, "sol.UI::ScrollArea*", 0, 6, { left = 200 })
    if scroll == nil then return nil, nil, nil end
    local content = read(function() return scroll:getContent() end)
    if content == nil then return nil, nil, nil end
    local grid = asLayout(content)
    if grid == nil then return nil, nil, nil end

    local owner = nil
    for _, candidate in ipairs({ content, grid, tableWidget }) do
        if memberOf(candidate, "insertRow") ~= nil and memberOf(candidate, "deleteRows") ~= nil then
            owner = candidate
            break
        end
    end
    if owner ~= nil and not rowOwnerReported then
        rowOwnerReported = true
        debugPrint("[PlatformRenamer] inject: rows belong to class="
            .. tostring(widgetClass(owner) or "?") .. " id=" .. tostring(widgetId(owner) or "-")
            .. " name=" .. tostring(widgetName(owner) or "-"))
    end

    local columns = nil
    if owner ~= nil then
        columns = tonumber(read(function() return owner:getNumCols() end))
    end
    if columns == nil then columns = tonumber(read(function() return grid:getNumCols() end)) end
    if columns == nil or columns < 1 then columns = CELLS_FALLBACK end
    return grid, columns, owner
end

--- Whether the cell at `index` really holds the widget we just put there. The id is the reliable
--- handle - native widgets have none, ours do - and the caller checks the row count either way, so a
--- widget without an id simply cannot be checked any further than that.
local function cellHolds(grid, index, widget)
    local wantId = widgetId(widget)
    if type(wantId) ~= "string" or wantId == "" then return true end
    return widgetId(read(function() return grid:getItem(index) end)) == wantId
end

--- Insert `row` (a list of cells) at `index`, with the ONE shape this build accepts - see
--- `INSERT_ROW_EMIT` above: `insertRow(index, cells, emit)`.
---
--- Defined HERE, before the probe, and not next to `swapRowCell` where it reads better: a `local` in
--- Lua only reaches forward, so a function that calls one declared further down compiles into a
--- GLOBAL lookup - `attempt to call a nil value (global 'insertRowAt')` - and the probe would die
--- before it could say anything.
---
--- The error text is logged with the tag of the caller: an engine error of the shape "bad argument
--- into '<signature>'" prints the real C++ signature, and dropping that text once already cost a
--- whole session. A few refusals are logged, not just the first, because two different calls can fail
--- for two different reasons.
local function insertRowAt(owner, row, index, tag)
    local ok, err = pcall(function() return owner:insertRow(index, row, INSERT_ROW_EMIT) end)
    if not ok and insertRowFailuresLogged < 4 then
        insertRowFailuresLogged = insertRowFailuresLogged + 1
        debugPrint("[PlatformRenamer] inject: `insertRow`(" .. tostring(tag or "?")
            .. ") refused: " .. tostring(err))
    end
    return ok
end

--- A throwaway `Table` with `numRows` rows of `columns` fresh cells, every cell a distinct `TextView`
--- whose text says which probe built it. Never attached to a window, never seen by the player, and
--- thrown away with the call. Returns the table, the rows it built, and the constructor shape that
--- worked - or nil.
local function probeTable(columns, numRows, tag)
    local tbl = keep(read(function() return api.gui.comp.Table.new(columns, "NONE") end))
    local shape = "Table.new(" .. tostring(columns) .. ", \"NONE\")"
    if tbl == nil then
        tbl = keep(read(function() return api.gui.comp.Table.new(columns) end))
        shape = "Table.new(" .. tostring(columns) .. ")"
    end
    if tbl == nil then return nil, nil, nil end

    local rows = {}
    for r = 1, numRows do
        local row = {}
        for c = 1, columns do
            -- `keep`: the cells are handed to the table by `addRow`, and a cell that is owned by UI
            -- code must never be collected by Lua - see `keptWidgets`.
            row[c] = keep(read(function()
                return api.gui.comp.TextView.new("probe-" .. tag .. "-" .. tostring(r) .. "-"
                    .. tostring(c))
            end))
            if row[c] == nil then return nil, nil, nil end
        end
        if not pcall(function() return tbl:addRow(row) end) then return nil, nil, nil end
        rows[r] = row
    end
    return tbl, rows, shape
end

--- How many rows a `Table` says it has, or nil.
local function rowCountOf(tbl)
    if tbl == nil then return nil end
    return tonumber(read(function() return tbl:getNumRows() end))
end

--- What the cell at `index` of a table's own layout reads. Only ever asked about a cell that was just
--- put there, so the widget is alive.
local function cellTextOf(tbl, index)
    local grid = asLayout(tbl)
    if grid == nil then return nil end
    return widgetText(read(function() return grid:getItem(index) end))
end

--- Force a collection, and say whether it survived.
---
--- In game 2026-10-16 an assert about `MemoryManager::Remove` - "Item is still owned by UI code" -
--- landed exactly between two probe lines: right after a row of Lua-built cells had been handed to a
--- `Table`, and before the next call. That is where a garbage collection of widgets the UI code owns
--- would land, and it is the reading the engine's own reference supports (a layout item is never
--- owned by Lua; giving one to a layout gives away its ownership). So the probe asks for a
--- collection ON PURPOSE now: either it passes and the widgets really are held by `keptWidgets`, or
--- it fails HERE, on a table of the mod's own, instead of in the middle of a player's window.
local function gcProbe(tag)
    local ok, err = pcall(function()
        if type(collectgarbage) == "function" then collectgarbage("collect") end
    end)
    if not gcReported or not ok then
        gcReported = true
        debugPrint("[PlatformRenamer] inject: probe: collectgarbage after " .. tag .. " -> ok="
            .. tostring(ok) .. ", " .. tostring(keptCount) .. " widget(s) held"
            .. ", error=" .. tostring(err))
    end
    return ok
end

-- Candidate names for the undocumented CELL setter, tried in order.
local CELL_SETTER_NAMES = { "setItem", "setCell", "setComponent", "setItemAt" }

--- Does this build offer a way to swap ONE cell, instead of taking the whole row out and putting it
--- back - the operation the engine asserted on in game 2026-10-16?
---
--- The reference lists no cell accessor for `comp.Table` at all (`addRow`, `insertRow`, `deleteRows`,
--- `deleteAll`, `setHeader`, `getNumRows`/`getNumCols`, `setColWidth` and friends). But a published mod
--- reaches cells with a TWO-argument `getItem(row, column)` -
--- `Better Finance Overview_1/res/scripts/pm_finance/gui/button.lua:27` and `table_view.lua:27`,
--- both 0-based on the column - which the reference does not list either. So the members are asked
--- directly, on a `Table` of the mod's own: read-only, cheap, and it decides which way a cell is
--- replaced (a one-cell swap, or row surgery).
---
--- Returns the name that worked on our own table, or nil.
local function probeCellSetter(tbl)
    -- 1. What the table actually offers. This is the only place the undocumented members show
    --    themselves, and it costs one line.
    local mt = getmetatable(tbl)
    local index = mt and mt.__index
    local names = {}
    if type(index) == "table" then
        for k in pairs(index) do
            if type(k) == "string" and (string.find(k, "Item") or string.find(k, "Cell")
                or string.find(k, "Row") or string.find(k, "Text")) then
                names[#names + 1] = k
            end
        end
        table.sort(names)
    end
    local listed = "none visible (__index is a " .. tostring(type(index)) .. ")"
    if #names > 0 then listed = table.concat(names, ", ") end
    debugPrint("[PlatformRenamer] inject: cell probe: `Table` members matching Item/Cell/Row/Text = "
        .. listed)

    -- 2. `Table:getItem(row, column)`, the accessor that mod uses. On a table that is not attached to
    --    a window there is no layout to read, so nil is a normal answer here - what matters is
    --    whether the member EXISTS.
    local okGet, cell = pcall(function() return tbl:getItem(0, 0) end)
    debugPrint("[PlatformRenamer] inject: cell probe: `getItem(0, 0)` -> ok=" .. tostring(okGet)
        .. ", class=" .. tostring(okGet and widgetClass(cell) or tostring(cell))
        .. ", text='" .. tostring(okGet and widgetText(cell) or "") .. "'")

    -- 3. The setter itself, on our own table and our own cell: which name takes (row, column,
    --    widget), and does the cell then hold what was put there?
    for _, name in ipairs(CELL_SETTER_NAMES) do
        if memberOf(tbl, name) ~= nil then
            local replacement = keep(read(function()
                return api.gui.comp.TextView.new("probe-set")
            end))
            local okSet, err = pcall(function() return tbl[name](tbl, 0, 0, replacement) end)
            local back = read(function() return tbl:getItem(0, 0) end)
            debugPrint("[PlatformRenamer] inject: cell probe: `" .. name .. "(0, 0, widget)` -> ok="
                .. tostring(okSet) .. ", the cell now reads '" .. tostring(widgetText(back))
                .. "', error=" .. tostring(err))
            if okSet then return name end
        end
    end
    debugPrint("[PlatformRenamer] inject: cell probe: no cell setter on this build ("
        .. table.concat(CELL_SETTER_NAMES, "/") .. ") - a cell is replaced by taking its row out")
    return nil
end

--- Ask the two questions the reference does not answer, on a `Table` of the mod's own: can a row be
--- taken out and put back with its own cells, and can one CELL be swapped without touching the row?
---
--- The whole injection rests on one of those, and there is no safe way to find out on the player's
--- table - a "no" there costs a row of the vanilla Terminaux tab. So the questions are asked on a
--- table created here, filled here, never attached to a window, never seen, and thrown away with the
--- call. Nothing of the engine's is touched, and every step is `pcall`ed and logged, so the answer
--- arrives as evidence whichever way it goes.
---
--- Three things in here were already wrong once, and all are worth reading before changing anything:
---
---   * **`deleteRows` takes a HALF-OPEN range.** The first probe called `deleteRows(0, 0)` - an empty
---     range - and the engine answered `ok=true, handed back nil` while the row count stayed at 1: a
---     silent no-op that read exactly like a refusal. Two installed mods had the answer all along:
---     `Constructeur IA` drops one row with `displayTable:deleteRows(index-1, index)`
---     (`ai_builder_new_connections_evaluation.lua:7700`) and `Statistics++` with
---     `displayTable:deleteRows(idx-1, idx)` (`statistics_vehicle_panel.lua:382`). So one row goes out
---     with `deleteRows(row, row + 1)` - and this probe proves that on a table of THREE rows, where
---     "one row out" and "no row out" cannot be confused.
---   * **`insertRow`'s shape is now KNOWN** (`insertRow(index, cells, emit)`, see `INSERT_ROW_EMIT`),
---     so the probe checks only what a table of our own CAN answer: the row count going in and coming
---     back. The CELLS of a table that is not attached to a window are not readable - in game the cell
---     read came back `nil` for both calls, because such a table never builds its layout - and that,
---     not a refusal, was hiding the successful order. The engine's own table IS attached, and there
---     the cell is read back by id after every swap.
---   * **A widget handed to the UI must be held by Lua.** See `keptWidgets`, and `gcProbe` just below:
---     the assert that landed between the last two lines of run six is exactly what happens when Lua
---     collects a cell the UI owns.
---
--- Returns true when a cell can be replaced on a table of the mod's own, false when neither way
--- works, and nil when the probe could not be set up at all. On the way it also fills
--- `cellSetterName` - the PREFERRED path, because it moves nothing the player can see.
local function proveRowSwap()
    local probe, probeRows, shape = probeTable(3, 3, "a")
    if probe == nil then
        debugPrint("[PlatformRenamer] inject: row probe: no `Table` could be created or filled (both"
            .. " documented shapes tried) - the engine's table is left untouched")
        return nil
    end

    -- 0. Everything is held now; a collection must therefore be uneventful. If it is not, the answer
    --    arrives here, on a private table, and the fix is somewhere else entirely.
    local gcOk = gcProbe("3 rows built and handed to a Table")
    local setter = probeCellSetter(probe)
    -- The setter is remembered as soon as it is proven, and it does NOT depend on the row experiment
    -- below: a build that cannot take a row apart can still swap one cell, and that is the path the
    -- injection prefers anyway - it moves nothing the player can see.
    if setter ~= nil then cellSetterName = setter end

    -- 1. ONE row out of three. The range is half-open, so the second argument is the row AFTER the
    --    last one to drop.
    local before = rowCountOf(probe)
    local okDelete, handedBack = pcall(function() return probe:deleteRows(0, 1) end)
    local afterDelete = rowCountOf(probe)
    debugPrint("[PlatformRenamer] inject: row probe: " .. shape .. " -> " .. tostring(before)
        .. " rows; deleteRows(0, 1) -> ok=" .. tostring(okDelete) .. ", " .. tostring(afterDelete)
        .. " rows, handed back " .. type(handedBack) .. " (" .. tostring(handedBack) .. ")")
    if not okDelete or before ~= 3 or afterDelete ~= 2 then
        debugPrint("[PlatformRenamer] inject: row probe: `deleteRows(0, 1)` did not take exactly one"
            .. " row out of three - the engine's table is left untouched")
        return setter ~= nil
    end

    -- 2. One row in, where it was told, built HERE. A row that landed at index 0 leaves `probe-x-1`
    --    there, which no other cell of that table holds - when the cells can be read at all.
    local tbl = probeTable(3, 1, "B")
    local fresh = {}
    for c = 1, 3 do
        fresh[c] = keep(read(function()
            return api.gui.comp.TextView.new("probe-x-" .. tostring(c))
        end))
        if fresh[c] == nil then return setter ~= nil end
    end
    local okInsert = tbl ~= nil and insertRowAt(tbl, fresh, 0, "probe: fresh row")
    local rowsAfterInsert = rowCountOf(tbl)
    local firstCell = tbl ~= nil and cellTextOf(tbl, 0) or nil
    debugPrint("[PlatformRenamer] inject: row probe: insertRow(0, cells, false) -> ok="
        .. tostring(okInsert) .. ", rows=" .. tostring(rowsAfterInsert) .. ", the first cell reads '"
        .. tostring(firstCell) .. "' (nil is normal here: a table that is not attached to a window"
        .. " never builds its layout)")
    if not okInsert or rowsAfterInsert ~= 2 then
        debugPrint("[PlatformRenamer] inject: row probe: `insertRow` did not add a row - the engine's"
            .. " table is left untouched")
        return setter ~= nil
    end

    -- 3. THE question, and the one that asserted in game on 2026-10-16: putting back a row that was
    --    taken out, with the cells the engine handed over (nothing - `handedBack` was nil). Then the
    --    put-back was refused. Two readings fit, and they lead to opposite designs:
    --
    --      * Lua collected the probe's own cells (nothing held them) and the engine asserted;
    --      * `deleteRows` destroys what it removes, so a removed row can never come back.
    --
    --    Every cell of this probe is now in `keptWidgets` and `gcProbe` has just forced a collection,
    --    so the second reading is the only one left if the put-back still fails. It is OFF by default
    --    (`PROBE_PUT_BACK_A_ROW`): the call asserts in every session, and the binary answered it.
    if not PROBE_PUT_BACK_A_ROW then
        debugPrint("[PlatformRenamer] inject: row probe: the removed row is NOT put back - that is the"
            .. " call the engine asserts on, one crash dump per session, for an answer the binary"
            .. " already gave. A row round trip is therefore UNPROVEN and is not used.")
        if setter ~= nil then
            debugPrint("[PlatformRenamer] inject: cell API PROVEN on a private table instead: `"
                .. setter .. "(row, column, widget)` swaps ONE cell")
            return true
        end
        return false
    end
    local putBack = insertRowAt(probe, probeRows[1], 0, "probe: put back the removed row")
    local rowsBack = rowCountOf(probe)
    local firstBack = cellTextOf(probe, 0)
    debugPrint("[PlatformRenamer] inject: row probe: the removed row goes back -> ok="
        .. tostring(putBack) .. ", rows=" .. tostring(rowsBack) .. ", the first cell reads '"
        .. tostring(firstBack) .. "'")
    if putBack and rowsBack == before then
        debugPrint("[PlatformRenamer] inject: row API PROVEN on a private table: a row goes out with"
            .. " `deleteRows(row, row + 1)` and comes back with its own cells")
        return true
    end
    debugPrint("[PlatformRenamer] inject: row probe: the removed row did NOT come back"
        .. (firstBack ~= nil and firstBack ~= "probe-a-1-1"
            and (" (it came back holding '" .. tostring(firstBack) .. "')") or "")
        .. " - a row cannot be rebuilt out of its own cells")

    if setter ~= nil then
        debugPrint("[PlatformRenamer] inject: cell API PROVEN on a private table instead: `" .. setter
            .. "(row, column, widget)` swaps ONE cell, so nothing has to be taken out of the table at"
            .. " all")
        return true
    end
    debugPrint("[PlatformRenamer] inject: neither a row round trip nor a cell setter works on this"
        .. " build - the engine's table is left untouched")
    return false
end

--- Replace the first cell of `row` with `widget`, by the cheapest way this build allows.
---
--- TWO WAYS, and the order is deliberate:
---
---   1. **`cellSetterName`, a ONE-CELL swap**, when the probe found such a member (`probeCellSetter`).
---      Nothing leaves the table and nothing is rebuilt: the engine's own widgets in the rest of the
---      row are never handed to Lua, never shelved, and cannot be lost if the call refuses.
---   2. **Row surgery**, the fallback the reference does document: `deleteRows(row, row + 1)` and an
---      `insertRow(index, cells, false)` putting the row back with our cell first. The row goes out
---      with a HALF-OPEN range, which is why the second argument is the row after the one to drop
---      (in game 2026-10-16 `deleteRows(0, 0)` reported success and removed nothing at all: an empty
---      range). `deleteRows(row, row + 1)` is the form two installed mods already use.
---
--- Returns an array whose FIRST entry is the vanilla cell that left the row - everything the engine
--- handed back is appended after it, so the caller can keep it all alive - or nil and why.
---
--- The delete and the insert are the two halves of ONE round trip: if the insert is refused, the row
--- is put back with the widgets the delete handed over, so a refusal - the case `proveRowSwap` exists
--- to avoid - still does not take a row away from the player.
local function swapRowCell(owner, grid, row, columns, widget)
    local rows = tonumber(read(function() return owner:getNumRows() end))
    local first = row * columns

    local cells = {}
    for i = 0, columns - 1 do
        local cell = read(function() return grid:getItem(first + i) end)
        if cell == nil then return nil, "no cell " .. tostring(first + i) end
        cells[i + 1] = cell
    end

    local before = cells[1]
    local displaced = { before }

    -- WAY 1: the one-cell setter.
    if cellSetterName ~= nil then
        -- The column has to be the cell we think it is. A table that answers a different cell on
        -- column 0 is not worth guessing about: nothing is changed and the row surgery above stays
        -- available on the next pass.
        local sameColumn = read(function() return owner:getItem(row, 0) end)
        local agrees = sameColumn == nil
            or widgetText(sameColumn) == widgetText(before)
            or widgetId(sameColumn) == widgetId(before)
        if not agrees then
            return nil, "`" .. cellSetterName .. "`(row, 0) is not the row's first cell"
        end

        local okSet, err = pcall(function() return owner[cellSetterName](owner, row, 0, widget) end)
        if not okSet then return nil, "`" .. cellSetterName .. "` refused: " .. tostring(err) end
        if tonumber(read(function() return owner:getNumRows() end)) ~= rows then
            return nil, "the row count changed across the cell swap"
        end
        -- The id is the one handle that says which widget sits where - the engine keys its callbacks
        -- by id, and native widgets have none. A cell that cannot report an id cannot be checked any
        -- further than the row count above, and the log line says which case this was.
        local wantId = widgetId(widget)
        local gotId = widgetId(read(function() return owner:getItem(row, 0) end))
        debugPrint("[PlatformRenamer] inject: row " .. tostring(row) .. ": `" .. cellSetterName
            .. "`(" .. tostring(row) .. ", 0, our cell) -> column 0 was "
            .. (sameColumn == nil and "unreadable before the swap"
                or ("'" .. tostring(widgetText(sameColumn)) .. "'"))
            .. ", the cell reports id '" .. tostring(gotId) .. "' (ours is '" .. tostring(wantId) .. "')")
        if type(wantId) == "string" and wantId ~= "" and gotId ~= wantId then
            return nil, "the cell swap went through but the cell does not hold our widget"
        end
        return displaced
    end

    -- WAY 2: row surgery.
    cells[1] = widget

    local okDelete, handedBack = pcall(function() return owner:deleteRows(row, row + 1) end)
    if not okDelete then return nil, "deleteRows refused: " .. tostring(handedBack) end
    if handedBack ~= nil and handedBack ~= before then displaced[#displaced + 1] = handedBack end

    if not insertRowAt(owner, cells, row, "swap: our cell") then
        -- Refused with our cell in the row: put the untouched row back, with the widgets the delete
        -- handed over. A row the player can still see matters more than anything else here.
        local restore = {}
        for i = 1, columns do restore[i] = cells[i] end
        restore[1] = before
        if not insertRowAt(owner, restore, row, "swap: put the vanilla row back") then
            return nil, "insertRow refused and the vanilla row could not be put back"
        end
        return nil, "insertRow refused our cell - the vanilla row was put back"
    end

    if tonumber(read(function() return owner:getNumRows() end)) ~= rows then
        return nil, "the row count changed across the round trip"
    end
    if not cellHolds(grid, first, widget) then
        return nil, "the row came back with the cell somewhere else"
    end
    return displaced
end

--- The platform number a cell shows, or nil when that cell is not a number at all. A cell is only
--- touched once it has proved to be the number: anything else is left alone and reported.
local function platformNumberOf(cell)
    if cell == nil or widgetClass(cell) ~= "sol.UI::TextView*" then return nil end
    local text = widgetText(cell)
    if type(text) ~= "string" then return nil end
    -- A bare number, or the number this mod wrote back with the name after it ("3 · Voie A"): in the
    -- "editable numbers" mode the vanilla cell carries the name, and must still read as platform 3.
    return tonumber(string.match(text, "^%s*(%d+)%s*$"))
        or tonumber(string.match(text, "^%s*(%d+) · "))
end

--- The engine's own (station, terminal) pair of a flat, 1-based platform number: the INVERSE of the
--- numbering the player reads, and the exact pair the engine half files a name under.
---
--- The forward walk is already in this workspace (`timetable_util.flatPlatformNumber`, itself a port
--- of the game's own `line_manager_panel`): a group lists its stations, each station lists its
--- terminals, and summing terminals until the pair is reached gives the flat number. Both axes are
--- 0-BASED, exactly like the keys of the engine half's state.
local function pairOfFlatNumber(groupEntity, flat)
    if groupEntity == nil or flat == nil then return nil end
    local group = read(function()
        return api.engine.getComponent(groupEntity, api.type.ComponentType.STATION_GROUP)
    end)
    if group == nil or group.stations == nil then return nil end

    local seen = 0
    for stationIdx, stationEntity in ipairs(toArray(group.stations)) do
        local station = read(function()
            return api.engine.getComponent(stationEntity, api.type.ComponentType.STATION)
        end)
        if station == nil or station.terminals == nil then return nil end
        local terminals = #toArray(station.terminals)
        if flat <= seen + terminals then return stationIdx - 1, flat - seen - 1 end
        seen = seen + terminals
    end
    return nil
end

--- One rename field, in place of one platform number.
---
--- The shape is the vanilla one: the window's own title bar renames the STATION with a
--- `Window::Title` TextView, a `TextInputField` and a pencil button. Here the number itself is the
--- TextView - clicking it hides the number and shows the field, focused and selected; Enter, or
--- losing focus, stores the name; Escape brings the number back.
---
--- The two widgets live in a box of OUR own, so the mode switch is `setVisible` on both and nothing
--- is ever built twice.
local function makeCell(groupEntity, stationIdx, terminalIdx, number, currentName)
    -- What the FIELD holds, and what is STORED: the name alone, or the number until a name exists.
    local text = currentName or tostring(number)

    local displayOf = displayName
    -- What the field currently SHOWS as the stored value: the name, or the number as a placeholder.
    -- `commit` compares against it, so a field the player merely clicked in and left alone stores
    -- nothing (see the comment there).
    local lastName = currentName

    -- Every property call below is guarded ON ITS OWN. This is a native API: one setter that is not
    -- what the documentation promised must cost one detail - not the whole field. The error line in
    -- `stdout.txt` names the exact call, which is how the `setText` signature below was found.
    local label = keep(api.gui.comp.TextView.new(displayOf(currentName)))
    call(function() label:setTooltip(tr("PLATFORM_RENAMER_CLICK_TO_RENAME")) end)

    --- NO SIZE API HERE, and that is measured: `api.gui.Size` is **nil** in this GUI state - the call
    --- threw `attempt to index field 'Size' (a nil value)` on every pass of the 2026-11-08 run. Every
    --- `setMinimumSize`/`setMaximumSize` in this mod had therefore ALWAYS been a silent no-op, and every
    --- width conclusion drawn from them was drawn on nothing.
    ---
    --- The same run measured the real cause: the hidden field reported **189x17** inside a 107 px box
    --- while the label reported **0x17**. A hidden widget is still laid out. So the field is not created
    --- until the player opens it - a widget that does not exist cannot take the box.
    local box, boxLayout   -- created further down; `showField` needs them at click time
    local field            -- created LAZILY by `showField`

    --- VERIFIED IN GAME 2026-10-16: `CTextInputField::setText` is `(string, bool)` and the boolean is
    --- REQUIRED. Calling it with the string alone throws
    ---
    ---     stack index 3, expected boolean, received no value:
    ---     (bad argument into 'void(const std::string&, bool)')
    ---
    --- `TextView:setText` does NOT need it (one-argument calls are in-game proven in the Timetables
    --- port, `timetable_ui.lua:975`, `:1447`), so this flag belongs to the input field only.
    --- `false` = emit nothing: the mod sets this text itself and must not look like a player edit.
    local function setFieldText(value)
        if field == nil then return end
        call(function() field:setText(value, false) end)
    end

    -- WHAT THIS MOD LAST PUT IN THE FIELD - tracked because writing it again is not harmless.
    --
    -- On this build `setText` resets the field's selection, so a write of the value the field ALREADY
    -- HOLDS is the difference between typing "Voie A" and ending up with "e". In game (2026-10-16) the
    -- log showed exactly that from the outside: three single-letter stores in a row on ONE row of the
    -- Terminaux table - `terminal=7 name='H' -> stored`, then `'R'`, then `'E'` - each keystroke having
    -- replaced the previous one instead of following it.
    local fieldState = { shown = text }

    --- Write the field's text ONLY when the field does not already say that.
    ---
    --- Compared with the FIELD, never with a memory of it: the player types straight into the widget and
    --- nothing tells us, so any cache of "what the field holds" is wrong the moment they touch the
    --- keyboard. One `getText` per write is nothing, and it removes both failure modes at once - a write
    --- that needlessly rewrites (and, on this build, resets the selection), and a write wrongly skipped
    --- when the text really had to change.
    local function writeFieldText(value)
        if value == nil then return end
        if field == nil then
            fieldState.shown = value
            return
        end
        if read(function() return field:getText() end) == value then
            fieldState.shown = value
            return
        end
        fieldState.shown = value
        call(function() field:setText(value, false) end)
    end

    -- The field is NOT built here any more: `showField` creates it on the first click.
    setFieldText(text)

    --- THE HIDDEN WIDGET STILL OCCUPIES THE BOX - measured, 2026-11-08.
    ---
    --- `setVisible(false, false)` hides a widget but does not un-measure it: in game the hidden field
    --- reported **189x17** inside a 110 px box while the label reported **0x17**. The box layout handed
    --- every pixel to the invisible field, so the name could never be drawn - which is why it was
    --- invisible on window open and why every width attempt seemed to do nothing.
    ---
    --- So visibility alone is not enough: the hidden one is also given ZERO width, and the visible one
    --- the full column. This is the only reason the label can render at all.
    --- Kept as a NO-OP: `api.gui.Size` does not exist in this state, and every sizing call that used it
    --- threw. Left in place so the call sites below stay readable, and so a future attempt that finds a
    --- real size API has one place to change.
    local function setWidth(_widget, _width)
    end

    local function showLabel()
        if field ~= nil then call(function() field:setVisible(false, false) end) end
        call(function() label:setVisible(true, false) end)
    end

    --- OPENED ON FIRST CLICK AND WIRED TO THE SAME HANDLERS as before. `commit` and `showDisplay` are
    --- defined further down, so they are declared here first: a `local function` further down would be a
    --- GLOBAL lookup at call time and read nil.
    local commit, showDisplay
    local function showField()
        if field == nil then
            field = keep(api.gui.comp.TextInputField.new(tr("PLATFORM_RENAMER_HINT")))
            call(function() field:setMaxLength(MAX_NAME_LENGTH) end)
            call(function() field:setText(text, false) end)
            call(function() field:onEnter(function() commit() end) end)
            -- Escape CANCELS, so it puts the field back to what the platform really is: without the
            -- reset, `refreshLabels` would refuse to correct the abandoned text (its guard treats text
            -- it did not write as the player's, rightly). "Nothing stored" must mean "nothing shown".
            call(function()
                field:onCancel(function()
                    writeFieldText(lastName or tostring(number))
                    showDisplay()
                end)
            end)
            -- The reference calls this one `OnFocusChange`; the engine does not bind that name (verified
            -- in game 2026-10-16), while siblings are lower case. Both spellings are tried, and a miss
            -- costs the commit-on-click-away nicety, never the field.
            local focusName = hookMember(field, { "onFocusChange", "OnFocusChange" }, function(hasFocus)
                if hasFocus == false then call(commit) end
            end)
            if focusName == nil and not focusHookReported then
                focusHookReported = true
                debugPrint("[PlatformRenamer] inject: this build has no focus-change callback on the"
                    .. " input field - a name is stored with Enter (Escape cancels) only")
            end
            if boxLayout ~= nil then call(function() boxLayout:addItem(field) end) end
        end
        call(function() label:setVisible(false, false) end)
        call(function() field:setVisible(true, false) end)
    end

    -- `Component.new(name)` with ONE argument is the form proven in game (the Timetables port's
    -- `Component.new("HorizontalLine")`). The id goes on separately, and the cell is still recognised
    -- on a later pass even when that fails: a cell that is not a numbered `TextView` is never touched.
    --
    -- NO `local` HERE (2026-11-17): `box` and `boxLayout` are declared at the top of this function so
    -- that `showField` can reach them. Re-declaring them with `local` created two NEW variables, and
    -- `showField` kept seeing the first, nil, `boxLayout` - so the field created by a click was never
    -- added to any layout: the label vanished and nothing appeared in its place.
    box = keep(api.gui.comp.Component.new("PlatformRenamer::Cell"))
    local boxId = nextId("cell")
    call(function() box:setId(boxId) end)
    boxLayout = keep(api.gui.layout.BoxLayout.new("HORIZONTAL"))
    -- The ONLY `setLayout` in this mod, and it is on a component we created ourselves: a second call
    -- on any component is a fatal, uncatchable engine assert. Deliberately NOT wrapped in `call`: a
    -- box that cannot take a layout must abort BEFORE the cell is swapped, or the number is lost.
    box:setLayout(boxLayout)
    boxLayout:addItem(label)
    -- `field` is NOT added here: `showField` adds it on the first click. Adding it now would put a widget
    -- in the box that the layout measures even while hidden (measured: 189 px of a 107 px box).

    -- WHO IS ON SCREEN AT THE START - decided only now that the box exists, so `showField` (always-open
    -- mode) has a layout to put the field in.
    if FIELD_ALWAYS_OPEN then
        showField()
    else
        showLabel()
    end

    -- THE HOST TABLE, and what it is actually worth (measured 2026-11-08).
    --
    -- Before the column API was found, the host measured **21x42** and nothing we asked for mattered.
    -- After `setMinColWidth(1, ...)` on the engine's own table the same host measured **107x54** - the
    -- freed width really does reach us. What stayed broken was inside it: the hidden field took the box
    -- and left the label 0 px. That is what the lazy field above fixes.
    --
    -- The table carries no behaviour of its own: it is one column, one row, one cell holding our box.
    -- The label/field switch stays inside the box, so nothing here ever needs a cell setter (there is
    -- none on this build).
    local host = keep(api.gui.comp.Table.new(1, "NONE"))
    -- THE ID IS WHAT MAKES THE PASS IDEMPOTENT: the next pass finds this id in the live row and knows
    -- the field is there, without ever calling into a widget it holds from an earlier frame.
    local hostId = nextId("host")
    call(function() host:setId(hostId) end)
    call(function() host:setColWidth(0, NAME_COLUMN_WIDTH) end)
    call(function() host:addRow({ box }) end)
    -- NO `pinWidth(host)` HERE, measured (2026-11-08): asking the table for 110 px did not change what
    -- the engine gave it (**21x42** before and after), and it clipped our own inner box from 110 down to
    -- 20 on the way. A request the engine ignores is not harmless when it also constrains what it drops.

    function showDisplay()
        -- Goes through the width-aware helpers on purpose: hiding a widget does not un-measure it, so
        -- the hidden one must also be given zero width or it keeps the box (measured 2026-11-08: the
        -- hidden field held 189 px and left the label at 0).
        if FIELD_ALWAYS_OPEN then
            showField()
        else
            showLabel()
        end
    end
    function commit()
        local typed = read(function() return field:getText() end)
        local name = ""
        if type(typed) == "string" then name = typed:gsub("^%s+", ""):gsub("%s+$", "") end
        if name == "" then name = nil end

        -- NOTHING TYPED, NOTHING TO STORE. The field's own text IS the current state (the name, or the
        -- number until a name exists), and Enter - or the focus change that ends an edit - fires as soon
        -- as the player has clicked in. Without this guard, clicking a field and pressing Enter stored
        -- the platform NUMBER as its name: in game 2026-10-16 the first line of the whole session was
        -- `edit group=563050 station=0 terminal=0 name='1' -> stored, 1 named platform(s)` - the
        -- placeholder becoming a name, and every later re-commit answering "unchanged" for nothing.
        local shown = lastName or tostring(number)
        if name == shown then
            -- `writeFieldText`, not a raw `setText`: the field already says this, and writing it back
            -- would reset the selection of a field the player is typing in.
            writeFieldText(shown)
            showDisplay()
            return
        end
        lastName = name

        -- Show it at once; `refreshLabels` then re-syncs every field from the published names, so a
        -- name the engine trims or rejects corrects itself on the next answer.
        call(function() label:setText(displayOf(name)) end)
        writeFieldText(name or tostring(number))
        -- THE DISPLAY IS LOGGED BECAUSE IT WAS NOT. On 2026-11-08 the client reported "the name is not
        -- displayed after the edit" while this very line had run: nothing in stdout.txt said what text
        -- the label received, so the report could not be answered from the log. One line per commit.
        debugPrint("[PlatformRenamer] commit: terminal=" .. tostring(terminalIdx)
            .. " label='" .. tostring(displayOf(name)) .. "' stored='" .. tostring(name) .. "'")
        rememberName(groupEntity, stationIdx, terminalIdx, name)
        -- A widget callback must not fire a script event: this queues, and `flushEdits` sends it from
        -- `guiUpdate`, the only hook where `game.interface` exists.
        queueEdit(groupEntity, stationIdx, terminalIdx, name)
        showDisplay()
    end

    -- Clicking the number is the trigger in CLICK MODE only. With `FIELD_ALWAYS_OPEN` the field is
    -- already open, so there is nothing to click - and the number the player sees is the engine's own
    -- cell, which this mod deliberately never touches.
    -- `util.MouseEvent.type` 2 is "mouse clicked".
    if not FIELD_ALWAYS_OPEN then
        call(function()
            label:setMouseListener(function(event)
                if event ~= nil and event.type == 2 then
                    showField()
                    call(function() field:selectAll() end)
                    call(function() field:setFocus() end)
                end
                return true
            end)
        end)
    end

    -- Enter, Escape and the focus hook are wired inside `showField`, at the moment the field is
    -- created: at this point it does not exist, and calling into nil is what threw
    -- `attempt to index a nil value (upvalue 'field')` on every pass of the 2026-11-08 run.

    return {
        -- What gets placed into the engine's layout: the one-column table that owns the width, not the
        -- box inside it. `swapRowCell` and `placeCell` both take this, and neither needs to know that
        -- our content sits one level deeper.
        box = host,
        hostId = hostId,
        inner = box,
        label = label,
        -- The field is created on the first click, so it CANNOT be captured here: `field` is still nil
        -- when this table is built. The getter is what lets the refresh pass see it once it exists.
        getField = function() return field end,
        number = number,
        groupEntity = groupEntity,
        stationIdx = stationIdx,
        terminalIdx = terminalIdx,
        -- Shared with `refreshLabels`, which must never clobber text that is not ours (see the note on
        -- `fieldState` in this function).
        state = fieldState,
    }
end

--- One demonstrator row, APPENDED to the end of the engine's own Terminaux table.
---
--- It exists because two questions cannot be answered on a table of the mod's own, since they are
--- about the engine's table and about INPUT:
---
---   1. does `Table:addRow` work on the table the game built? (the probe only proves it for ours)
---   2. **does a widget inside that table receive mouse events at all?** The vanilla cells do not
---      react to a click - the number has never been clickable - and if the table swallows input,
---      then no design that puts a field inside a cell can ever work, in place of the number or
---      anywhere else in that table. That single fact decides what can be built.
---
--- Appended, never inserted: nothing of the engine's is moved, removed or destroyed, and the row goes
--- away with the window. It is only built while the row API is unproven, so it can never end up next
--- to a real injected field.
local function attachTestRow(owner, columns)
    if testRowAdded or owner == nil then return end
    testRowAdded = true

    local probe = keep(api.gui.comp.TextView.new(tr("PLATFORM_RENAMER_CLICK_TO_RENAME")))
    call(function()
        probe:setMouseListener(function(event)
            if event ~= nil then
                debugPrint("[PlatformRenamer] test row: MOUSE event type=" .. tostring(event.type)
                    .. " arrived")
            end
            return true
        end)
    end)

    local typed = keep(api.gui.comp.TextInputField.new(tr("PLATFORM_RENAMER_HINT")))
    call(function()
        typed:onEnter(function()
            debugPrint("[PlatformRenamer] test row: Enter, the field reads '"
                .. tostring(read(function() return typed:getText() end)) .. "'")
        end)
    end)
    -- NOT `setMouseListener` on the field: it installs its OWN listener, and a second one hits
    -- `CComponent::SetMouseListener` `Assertion '!m_eventData->mouseListener' failed` - verified in
    -- game 2026-10-16, where that assert is exactly the `ui error: function: ...` in this run. One
    -- listener per widget, and a text field already has its one.

    -- One component we create, one layout, set exactly once: the same shape as a real cell.
    local box = keep(api.gui.comp.Component.new("PlatformRenamer::TestRow"))
    call(function() box:setId(nextId("test")) end)
    local boxLayout = keep(api.gui.layout.BoxLayout.new("HORIZONTAL"))
    box:setLayout(boxLayout)
    boxLayout:addItem(probe)
    boxLayout:addItem(typed)

    local cells = { box }
    for i = 2, (columns or CELLS_FALLBACK) do
        local pad = keep(api.gui.comp.Component.new("PlatformRenamer::Pad"))
        call(function() pad:setId(nextId("pad")) end)
        cells[i] = pad
    end

    local ok, err = pcall(function() return owner:addRow(cells) end)
    debugPrint("[PlatformRenamer] test row: `addRow` on the ENGINE's table with "
        .. tostring(columns or CELLS_FALLBACK) .. " cell(s) -> ok=" .. tostring(ok)
        .. ", error=" .. tostring(err) .. ", rows now " .. tostring(rowCountOf(owner)))
    debugPrint("[PlatformRenamer] test row: it is the LAST row of the Terminaux table - click its"
        .. " text, type, press Enter, and send the lines that contain 'test row'")
end

--- The layout a row's cell offers to add to, if it offers one at all.
---
--- In game a row's cell is often a LAYOUT rather than a widget: `wrap`, the cell that shows "0/79",
--- is a `CBoxLayout` with two children (probe v9, 2026-10-16), and a layout answers `addItem`
--- directly. A cell that is a plain widget may still own a layout, so `getLayout()` is tried second -
--- one of the two shapes is what every cell in that table really is.
local function addableHost(cell)
    if cell == nil then return nil end
    if read(function() return cell.addItem end) ~= nil then return cell end
    local layout = read(function() return cell:getLayout() end)
    if layout ~= nil and read(function() return layout.addItem end) ~= nil then return layout end
    return nil
end

--- Place `widget` without replacing anything: added to a layout the engine already has.
---
--- The binary settled what the reference left open (see the block at the top of this file): `UI::Table`
--- has NO cell setter, and `deleteRows` does not give a removed row's cells back, so a cell cannot be
--- swapped and a row cannot be rebuilt out of its own cells. What is left is ADDING - the one mutation
--- of the engine's UI that has never been refused, in game or here.
---
--- Two hosts, in order:
---
---   1. the row's OWN second cell (`wrap`) when it is, or owns, a layout - so the field appears on the
---      row it belongs to, right where the number was, with "0/79" and the lines still visible;
---   2. the Terminaux page's own layout, which probe v9 proved accepts `addItem` - the fields then end
---      up in one block under the table.
---
--- Returns the host it used, or nil and why. A refusal costs one field, never a row the player sees.
local function placeCell(grid, page, row, columns, widget)
    local first = row * columns
    local host = addableHost(read(function() return grid:getItem(first + 1) end))
    local where = PLACE_ROW_CELL
    if host == nil then
        local pageLayout = page ~= nil and read(function() return page:getLayout() end) or nil
        if pageLayout ~= nil and read(function() return pageLayout.addItem end) ~= nil then
            host, where = pageLayout, PLACE_PAGE
        end
    end
    if host == nil then
        return nil, "no layout in the row, and none on the page, accepts `addItem`"
    end
    -- WHERE IN THE HOST, and why index 0: the host is the row's capacity cell ("0/79"). Appending
    -- would put the name AFTER the capacity - the shape the client rejected on 2026-11-08. Asking for
    -- index 0 puts the name immediately after the platform number:
    --     [ 1 ] [ Voie A ] [ 0/79 ] [ lignes ]
    -- THE ITEM COMES FIRST (2026-11-18): published mods call `layout:insertItem(button, 0)`
    -- (Advanced Statistics, CommonAPI-style `topLayout:insertItem(w, insertAt)`). This used to call
    -- `insertItem(0, widget)`, which was refused every time and silently fell back to `addItem` - the
    -- reason the name always landed AFTER the capacity.
    local inserted = pcall(function() return host:insertItem(widget, 0) end)
    if inserted then return where, "insertItem(0)" end
    local ok, err = pcall(function() return host:addItem(widget) end)
    if not ok then return nil, where .. " refused `addItem`: " .. tostring(err) end
    return where, "addItem"
end

--- The field this mod already built for one (station, terminal), if it is STILL ALIVE.
---
--- This replaces the old id-in-the-cell test, which does not survive the new placement: the number's
--- cell is no longer replaced, so the cell never carries our id. What identifies a row as ours is now
--- the field itself - and an engine that rebuilds the table destroys our box with the rest, which is
--- exactly when `check` says no and the field is built again.
--- IS THIS INJECTED FIELD STILL THERE? The only question that can be asked SAFELY about a widget
--- held from an earlier frame.
---
--- A destroyed component cannot be interrogated: a method call on one is a virtual call through a
--- freed vtable, and that is an access violation `pcall` cannot see. The 2026-11-13 22:31 dump is
--- exactly that - exception `0xC0000005` with the instruction pointer at `0x100000000`, a call to a
--- garbage address, reached from this file's `guiUpdate`, one line after the geometry pass had
--- finished reading cells the engine had just handed back.
---
--- So every read of a stored widget asks here first, and NO CHECKER MEANS NOT ALIVE: a field we
--- cannot prove is alive is rebuilt, which costs a duplicate at worst and never a crash. The old
--- fallback - `item.label:isVisible()` inside a pcall - was the crash itself, since the pcall guards
--- the Lua error, not the access violation.
---
--- 2026-11-17 - THE DUPLICATES. "No checker means not alive" had a price that was called "a duplicate
--- at worst" and turned out to be the whole bug: on the client, `liveness` answered no on EVERY
--- maintenance pass, so every 240 frames a new field was built and inserted next to the previous
--- ones - 1, then 2, then 3 cells per row while the window stayed open.
---
--- So liveness is no longer asked of a stored widget at all. It is READ OFF THE LIVE TREE: every pass
--- walks the cells the engine hands over THIS frame (always safe - they are fresh) and collects the
--- ids of our hosts found in them. A field is alive exactly when its host id was seen in the latest
--- pass. A rebuilt table holds no id of ours, so its fields are placed again; an untouched one holds
--- them, so nothing is added. No member of an old widget is ever called to find out.
local byHostId = {}      -- host id -> the fields table `makeCell` returned, for every field ever made
local aliveIds = {}      -- host id -> true, for the hosts seen in the live tree on the latest pass

local function liveness(item)
    return item ~= nil and item.hostId ~= nil and aliveIds[item.hostId] == true
end

--- The ids of OUR widgets directly inside a layout the engine handed over this frame.
local function ourIdsIn(layout, into)
    if layout == nil then return into end
    local n = tonumber(read(function() return layout:getNumItems() end)) or 0
    for i = 0, math.min(n, 200) - 1 do
        local id = widgetId(read(function() return layout:getItem(i) end))
        if type(id) == "string" and string.sub(id, 1, #MY_ID_PREFIX) == MY_ID_PREFIX then
            into[#into + 1] = id
        end
    end
    return into
end

--- The live field for one (group, station, terminal) among a list of host ids just read off the tree.
local function fieldAmong(ids, groupEntity, stationIdx, terminalIdx)
    for _, id in ipairs(ids) do
        local item = byHostId[id]
        if item ~= nil and item.groupEntity == groupEntity and item.stationIdx == stationIdx
            and item.terminalIdx == terminalIdx then
            return item
        end
    end
    return nil
end

--- THE REAL GEOMETRY OF A WIDGET, read instead of assumed.
---
--- Everything this mod tried so far changed a *requested* size. What decides the rendering is the box
--- the engine actually gave the widget, and the only way to learn it is to ask:
---
---     comp.Component:calcMinimumSize()   the size the widget asks for
---     comp.Component:getContentRect()    the box it was actually laid out in
---
--- There is no `getSize` on a Component, and no text measurement anywhere in the API, which is why the
--- name column was guessed at twice and overlapped twice (in game 2026-11-08: "c'est encore pire").
--- The field names of those returned objects are NOT documented, so every one of them is probed
--- separately and printed as found: a wrong guess costs a "nil" in the log, never an error.
local function numField(obj, name)
    if obj == nil then return nil end
    return read(function() return obj[name] end)
end

local function geometryText(widget)
    if widget == nil then return "nil" end
    local parts = { "class=" .. tostring(widgetClass(widget) or "?") }

    local min = read(function() return widget:calcMinimumSize() end)
    if min ~= nil then
        -- `w`/`h`, as Statistics++ reads them (`size.w, size.h`); `x`/`y` came back nil in game.
        parts[#parts + 1] = "min=" .. tostring(numField(min, "w") or numField(min, "x")) .. "x"
            .. tostring(numField(min, "h") or numField(min, "y"))
    end

    local max = read(function() return widget:getMaximumSize() end)
    if max ~= nil then
        parts[#parts + 1] = "max=" .. tostring(numField(max, "x")) .. "x" .. tostring(numField(max, "y"))
    end

    local rect = read(function() return widget:getContentRect() end)
    if rect == nil then
        parts[#parts + 1] = "rect=nil"
        return table.concat(parts, " ")
    end

    -- Three shapes a rect may plausibly take; only the ones that answer are printed.
    local x, y = numField(rect, "x"), numField(rect, "y")
    local w = numField(rect, "w") or numField(rect, "width")
    local h = numField(rect, "h") or numField(rect, "height")
    if x ~= nil or w ~= nil then
        parts[#parts + 1] = "rect=" .. tostring(x) .. "," .. tostring(y)
            .. " " .. tostring(w) .. "x" .. tostring(h)
    end
    local pos = numField(rect, "pos")
    if pos ~= nil then
        parts[#parts + 1] = "pos=" .. tostring(numField(pos, "x")) .. "," .. tostring(numField(pos, "y"))
    end
    local size = numField(rect, "size")
    if size ~= nil then
        parts[#parts + 1] = "size=" .. tostring(numField(size, "x")) .. "x" .. tostring(numField(size, "y"))
    end
    for _, other in ipairs({ "left", "top", "right", "bottom" }) do
        local v = numField(rect, other)
        if v ~= nil then parts[#parts + 1] = other .. "=" .. tostring(v) end
    end
    return table.concat(parts, " ")
end


---
--- Idempotent by construction: a cell that already carries one of our ids is left alone, so this can
--- run as often as it likes without ever building two fields in the same cell. `quiet` is set on the
--- passes where finding nothing is the expected outcome - the engine fills the table between the two
--- looks, and the maintenance pass normally finds everything already in place.
local function injectRenameFields(window, entity, quiet, resync)
    -- What is alive is re-read from scratch on every pass (see `liveness`): nothing from the previous
    -- frame is trusted, so a pass that finds no table also leaves nothing to write into.
    aliveIds = {}
    injected = {}

    local page, tabIndex = terminalsPage(window)
    if page == nil then
        if not quiet then
            debugPrint("[PlatformRenamer] inject: no Terminaux tab under '"
                .. tostring(announcedWindowId) .. "' - nothing injected")
        end
        return
    end

    local grid, columns, owner = terminalsGrid(page)
    if grid == nil then
        if not quiet then
            debugPrint("[PlatformRenamer] inject: tab " .. tostring(tabIndex)
                .. " found but no table grid inside it - nothing injected")
        end
        return
    end

    local count = tonumber(read(function() return grid:getNumItems() end))
    if count == nil or count < columns then
        if not quiet then
            debugPrint("[PlatformRenamer] inject: tab " .. tostring(tabIndex)
                .. " table not filled yet (" .. tostring(count or "?") .. " cell(s))")
        end
        return
    end

    -- THE PROBE runs once per session, for the log: it says whether this build lets a row be taken
    -- apart and put back, and it dumps the members of `Table`. The binary already answered the member
    -- question (see the block at the top of this file), so this is confirmation - NOT a gate: the
    -- fields go in by adding them to a layout, which needs no row surgery at all.
    if not probeDone then
        probeDone = true
        rowApiProven = proveRowSwap()
        debugPrint("[PlatformRenamer] inject: a row round trip is " .. (rowApiProven == true
            and "POSSIBLE on this build" or "not possible on this build")
            .. " - the fields are placed without touching a row")
    end

    -- The tables own answer when it has one; the item count is the fallback, and it is the same
    -- number either way (cells per row x rows).
    local rows = tonumber(read(function() return owner:getNumRows() end))
        or math.floor(count / columns)
    local mine, added, skipped = 0, 0, 0

    -- Our hosts that went under the table (the fallback placement), read once per pass.
    local pageIds = ourIdsIn(read(function() return page:getLayout() end), {})
    for row = 0, rows - 1 do
        local index = row * columns
        local cell = read(function() return grid:getItem(index) end)
        if cell == nil then break end

        -- The first cell is still the platform number: nothing replaces it any more, it is only hidden
        -- once its field is in place. That is what makes the pair readable on EVERY pass, including
        -- after the engine has rebuilt the table.
        local number = platformNumberOf(cell)
        local stationIdx, terminalIdx = nil, nil
        if number ~= nil then stationIdx, terminalIdx = pairOfFlatNumber(entity, number) end

        -- THE COLUMN WIDTHS, asked of the TABLE - `owner`, not `grid`.
        --
        -- `grid` is the scroll area's CONTENT (where `getItem` lives); the object that answers
        -- `getNumCols`/`setMinColWidth` is the table widget, which `terminalsGrid` already identifies as
        -- its third return value. Calling the API on the wrong one throws "nil value (method)", which is
        -- exactly what the first run did.
        --
        -- Re-applied on every pass: the engine rebuilds the table when it repopulates it.
        if TUNE_ENGINE_COLUMNS and columns ~= nil and columns >= 3 then
            local tableOwner = owner or grid
            call(function() tableOwner:setMinColWidth(1, CAPACITY_COL_MIN_WIDTH) end)
            call(function() tableOwner:setMaxColWidth(columns - 1, LINES_COL_MAX_WIDTH) end)
        end

        -- ONE PROBE, ONCE PER SESSION: does the ENGINE's own number TextView accept `setText`?
        --
        -- This decides the whole presentation. If it does, the row can read `Voie A (1)` in the
        -- game's OWN cell - no hidden column (so no empty slot, which the client saw on 2026-11-08),
        -- no fourth visual group, nothing added to a table that has no cell setter. If it does not,
        -- the hide-and-label path stays and the empty slot is structural, not a bug to chase.
        -- The original text is written back immediately, so a refusal leaves the row as found.
        if not engineTextProbeDone and number ~= nil then
            engineTextProbeDone = true
            local original = widgetText(cell)
            local okW, errW = pcall(function() cell:setText("PR" .. tostring(number)) end)
            local after = widgetText(cell)
            local okR = pcall(function() cell:setText(original) end)
            debugPrint("[PlatformRenamer] probe: engine number TextView setText -> ok=" .. tostring(okW)
                .. " after='" .. tostring(after) .. "' restored=" .. tostring(okR)
                .. " error=" .. tostring(errW))
        end

        -- Our ids in THIS row, read off the cell the engine handed over this frame.
        local rowIds = {}
        if stationIdx ~= nil then
            rowIds = ourIdsIn(addableHost(read(function() return grid:getItem(index + 1) end)), {})
        end
        local existing = stationIdx ~= nil and (fieldAmong(rowIds, entity, stationIdx, terminalIdx)
            or fieldAmong(pageIds, entity, stationIdx, terminalIdx)) or nil

        if stationIdx == nil then
            skipped = skipped + 1
            if skipped == 1 and not quiet then
                debugPrint("[PlatformRenamer] inject: row " .. tostring(row)
                    .. " left alone (first cell is " .. tostring(widgetLabel(cell))
                    .. " / " .. tostring(widgetClass(cell) or "?")
                    .. ", platform number " .. tostring(number or "-") .. ")")
            end
        elseif existing ~= nil or #rowIds > 0 then
            -- Already ours, and proven alive by the tree itself: the maintenance pass doing its job.
            -- A row holding an id of ours that this session does not know (`existing == nil`) is still
            -- ours - it gets no second field, it just cannot be re-synced.
            mine = mine + 1
            if existing ~= nil then
                aliveIds[existing.hostId] = true
                injected[#injected + 1] = existing
            end
            if HIDE_THE_NUMBER_CELL then
                call(function() cell:setVisible(false, false) end)
            end
        else
            local fields = makeCell(entity, stationIdx, terminalIdx, number,
                nameOf(entity, stationIdx, terminalIdx))

            -- WAY 1, the user's wish, and only when the engine has proved it CAN do it: swap the one
            -- cell (the setter, if this build ever grows one) or take the row out and put it back.
            local placed, why, displaced, how = nil, nil, nil, nil
            if cellSetterName ~= nil or rowApiProven == true then
                local back, swapWhy = swapRowCell(owner, grid, row, columns, fields.box)
                if back ~= nil then
                    placed, displaced = "the row's own first cell", back
                else
                    why = swapWhy
                end
            end

            -- WAY 2, always available: ADD the field to a layout the engine already has, and hide the
            -- number instead of destroying it. Nothing leaves the table, so nothing can be lost.
            if placed == nil then
                local where
                where, how = placeCell(grid, page, row, columns, fields.box)
                if where ~= nil then
                    placed = where
                    if HIDE_THE_NUMBER_CELL then
                        -- Hidden, not removed: the engine created it, it stays alive, and
                        -- `setVisible` is reversible - the same call the field itself uses.
                        call(function() cell:setVisible(false, false) end)
                        shelvedCount = shelvedCount + 1
                        shelvedCells[#shelvedCells + 1] = cell
                    end
                else
                    why = how or why
                end
            end

            if placed == nil then
                -- One refusal is the answer for the whole table: do not hammer a table that said no,
                -- and do not lose a second row to it either. The demonstrator row is appended ONLY
                -- when nothing has been placed at all, so it can never sit next to a real field.
                debugPrint("[PlatformRenamer] inject: row " .. tostring(row) .. " refused ("
                    .. tostring(why) .. ") - no field injected, the rest of the table untouched")
                if added == 0 then call(function() attachTestRow(owner, columns) end) end
                return
            end

            if placed ~= "the row's own first cell" then
                if placementKind == nil then
                    placementKind = placed
                    debugPrint("[PlatformRenamer] inject: the fields go into " .. placed
                        .. " via " .. tostring(how) .. "; the platform number is left visible")
                end
            else
                -- The engine handed the row's cells back: kept alive and never touched again. It
                -- created those widgets and may still hold them.
                shelvedCount = shelvedCount + 1
                shelvedCells[#shelvedCells + 1] = displaced[1]
                for i = 2, #displaced do
                    shelvedCells[#shelvedCells + 1] = displaced[i]
                end
            end

            byHostId[fields.hostId] = fields
            aliveIds[fields.hostId] = true
            injected[#injected + 1] = fields
            added = added + 1
        end
    end

    if added > 0 or not quiet then
        local kept = shelvedCount > 0
            and (", " .. tostring(shelvedCount) .. " vanilla cell(s) kept") or ""
        debugPrint("[PlatformRenamer] inject: " .. tostring(added) .. " field(s) added, "
            .. tostring(mine) .. " already there, " .. tostring(skipped) .. " row(s) left alone ("
            .. tostring(rows) .. " row(s) x " .. tostring(columns) .. " cell(s), entity "
            .. tostring(entity) .. kept .. ")")
    end

    -- INTRUSIVE on purpose: the REAL boxes, once per window, on a pass where our widgets exist.
    --
    -- Twice now a sizing attempt changed nothing in game, and twice the reason was unknowable from the
    -- log. This prints what the engine actually gave every cell of the first rows and every widget of
    -- ours, so the next decision is made on measurements instead of on hope.
    --
    -- It sits OUTSIDE the summary block on purpose: that block is skipped on the quiet maintenance
    -- passes, and the maintenance pass is the only one where our widgets already exist - so inside it
    -- the probe could never fire. The offline suite caught exactly that.
    -- Three looks, not one: a cap applied in one pass can only be judged on the NEXT layout, so a single
    -- measurement would always read the layout that existed before the cap. Comparing look 1 and look 3
    -- is what actually answers "does `setMaximumSize` shrink an engine cell?".
    if not resync and geometryLooks < 3 and mine > 0 and columns ~= nil then
        geometryLooks = geometryLooks + 1
        debugPrint("[PlatformRenamer] geom: look=" .. tostring(geometryLooks))
            debugPrint("[PlatformRenamer] geom: grid columns=" .. tostring(columns)
                .. " rows=" .. tostring(rows))
            for row = 0, math.min(rows - 1, 2) do
                for col = 0, columns - 1 do
                    local c = read(function() return grid:getItem(row * columns + col) end)
                    if c ~= nil then
                        debugPrint("[PlatformRenamer] geom: row=" .. tostring(row)
                            .. " col=" .. tostring(col) .. " " .. geometryText(c))
                    else
                        debugPrint("[PlatformRenamer] geom: row=" .. tostring(row)
                            .. " col=" .. tostring(col) .. " <no cell>")
                    end
                end
            end
            -- NO EXTRA PROBE HERE ANY MORE. The per-cell `setMaximumSize` experiment is closed (measured
            -- identical before/after in game), and the column widths are now asked of the TABLE every
            -- pass. What answers "did it work" is already in this look: the `row=0 col=1/col=2` rects
            -- and `geom: ours label`, compared between look 1 and look 3.

            -- ONLY A FIELD WE CAN PROVE IS ALIVE IS READ HERE. `injected[1]` is the FIRST field this
            -- window ever took, and the vanilla table is rebuilt when the station's data changes -
            -- which is exactly what deleting a station module does. After that rebuild it points at a
            -- destroyed widget, and every member below is a call through freed memory. This was the
            -- 2026-11-13 22:31 crash: the cell loop above finished clean on the NEW cells, then the
            -- dump read the OLD field.
            local item = injected[1]
            if not liveness(item) then item = nil end
            if item ~= nil then
                debugPrint("[PlatformRenamer] geom: ours host " .. geometryText(item.box))
                if item.inner ~= nil then
                    debugPrint("[PlatformRenamer] geom: ours inner " .. geometryText(item.inner))
                end
                debugPrint("[PlatformRenamer] geom: ours label " .. geometryText(item.label))
                local gf = item.getField ~= nil and item.getField() or nil
                debugPrint("[PlatformRenamer] geom: ours field " .. geometryText(gf))
            end

            -- The engine's columns are capped per row in the loop above; their boxes are logged there,
            -- once, so this probe stays about "what did the engine actually lay out".

            -- The in-cell attempt, measured once per session: does the engine's number column WIDEN
            -- when its text grows? If it does, a name can be read there with perfect alignment and no
            -- added widget - the only path left, since the table has no free width to give us.
            if WRITE_INTO_ENGINE_CELL and not cellWriteReported then
                cellWriteReported = true
                local firstCell = read(function() return grid:getItem(0) end)
                if firstCell ~= nil then
                    local name = nameOf(entity, 0, 0)
                    debugPrint("[PlatformRenamer] cellwrite: BEFORE " .. geometryText(firstCell)
                        .. " text='" .. tostring(widgetText(firstCell)) .. "'")
                    call(function()
                        firstCell:setText("1 (" .. tostring(name or "Voie A") .. ")")
                    end)
                    debugPrint("[PlatformRenamer] cellwrite: AFTER  " .. geometryText(firstCell)
                        .. " text='" .. tostring(widgetText(firstCell)) .. "'")
                end
            end
    end
end

--- Re-sync every injected field from the last published names. A field the player is editing right
--- now is left alone, and a field whose widget is gone is dropped - the engine rebuilds this table,
--- and it destroys what it rebuilds.
local function refreshLabels()
    -- In the engine state there is no GUI to re-sync: `handleEvent` runs on both halves.
    if not hasGui() then return 0 end
    local kept, live = {}, 0
    for _, item in ipairs(injected) do
        -- SEE `liveness`: no checker means not alive, and nothing is ever asked OF the widget itself.
        local isAlive = liveness(item)
        if isAlive then
            local itemField = item.getField ~= nil and item.getField() or nil
            -- WHAT SAYS "THE PLAYER IS EDITING THIS" depends on the mode. With the number hidden the
            -- field is ALWAYS on screen, so visibility says nothing - FOCUS does (`hasFocus` is a
            -- documented `comp.Component` method, the input field inherits it). In click mode the
            -- field is only visible while it is open, which was the signal all along.
            local editing
            if FIELD_ALWAYS_OPEN then
                local focused = itemField ~= nil and read(function() return itemField:hasFocus() end) or nil
                if focused == nil and not focusQueryReported then
                    focusQueryReported = true
                    debugPrint("[PlatformRenamer] inject: this build does not answer `hasFocus` on the"
                        .. " input field - a name published while the player types may overwrite what"
                        .. " is being typed (Enter still stores the right name)")
                end
                editing = focused == true
            else
                -- click mode: the field is only on screen while it is open, which is the signal
                editing = itemField ~= nil and read(function() return itemField:isVisible() end) == true
            end
            -- A field that refuses a text is a destroyed one: dropping it here is what stops the list
            -- from filling with corpses that the next publish would walk over.
            local ok = true
            if not editing then
                local name = nameOf(item.groupEntity, item.stationIdx, item.terminalIdx)
                local stored = name or tostring(item.number)
                -- The label shows the NAME only: the platform number is visible in the engine's own cell,
                -- so repeating it here would show it twice. An unnamed platform reads as an empty
                -- column, which is the honest reading of "this platform has no name".
                local labelText = displayName(name)

                -- THE LABEL IS ALWAYS RESYNCHRONISED, and that is a correction.
                --
                -- It used to sit behind the field's guard. The window opens BEFORE the engine has
                -- published the names, so the label is built with no name, and on every later pass the
                -- guard declined to correct it. In game on 2026-11-08 that is exactly what the client
                -- saw: "[ Voie A ] est invisible à l'ouverture de la fenêtre", and the stored name only
                -- appeared after an unrelated edit. The label is never typed into, so there is nothing
                -- to protect here; one `pcall` per pass costs nothing.
                if syncReported[item.stationIdx .. ":" .. item.terminalIdx] ~= labelText then
                    syncReported[item.stationIdx .. ":" .. item.terminalIdx] = labelText
                    debugPrint("[PlatformRenamer] sync: station=" .. tostring(item.stationIdx)
                        .. " terminal=" .. tostring(item.terminalIdx)
                        .. " label='" .. tostring(labelText) .. "' stored='" .. tostring(stored) .. "'")
                end
                ok = pcall(function() item.label:setText(labelText) end)

                -- THE FIELD is the opposite: it MAY hold the player's own typing, so it is rewritten
                -- only when what it holds is something this mod put there. Losing a half-typed name is
                -- the one failure the player cannot work around.
                if ok then
                    local current = itemField ~= nil
                        and read(function() return itemField:getText() end) or item.state.shown
                    local ours = (current == nil) or (current == stored)
                        or (current == item.state.shown)
                    if ours then
                        if itemField ~= nil and current ~= stored then
                            pcall(function() itemField:setText(stored, false) end)
                        end
                        item.state.shown = stored
                    end
                end
            end
            if ok then
                kept[#kept + 1] = item
                live = live + 1
            end
        end
    end
    injected = kept
    return live
end

------------------------------------------------------------
-- TEXT HELPERS
------------------------------------------------------------

--- The first non-empty text at or just under a widget (the vanilla "0/79" cell is a box holding a
--- TextView and an icon). Only ever called on cells handed over this frame.
local function textInside(cell, depth)
    if cell == nil then return nil end
    local own = widgetText(cell)
    if type(own) == "string" and own ~= "" then return own end
    if (depth or 0) >= 2 then return nil end
    local layout = asLayout(cell)
    if layout == nil then return nil end
    local n = tonumber(read(function() return layout:getNumItems() end)) or 0
    for i = 0, math.min(n, 8) - 1 do
        local found = textInside(read(function() return layout:getItem(i) end), (depth or 0) + 1)
        if found ~= nil then return found end
    end
    return nil
end

------------------------------------------------------------
-- EDITABLE NUMBERS (2026-11-18, the default): the vanilla table stays, its "Quais" cells edit
------------------------------------------------------------
--
-- What the replacement taught, in game: hiding the vanilla table costs what it shows that the mod
-- cannot rebuild - the Attente column came out EMPTY (mirroring a hidden table's text gives nothing),
-- and the pool row (the station icon and its passenger counter) was simply gone.
--
-- So the vanilla table is left entirely alone, and only its first column changes:
--   * the number cell READS the name: `setText("3 · Voie A")` on the engine's own TextView, which
--     was measured to work (2026-11-08: `setText -> ok=true`). It was clipped then because the column
--     did not widen; the column width is a property of the TABLE, so `setMinColWidth(0, ...)` on the
--     engine's table gives it the room (the same call measurably widened column 1 on 2026-11-08);
--   * a click on the number opens ONE shared editor at the top of the tab - "Quai 3 : [ Voie A ]".
--     Nothing is put inside a cell, so there is no layout to fight and nothing to duplicate.
--
-- A vanilla number cell is hooked once: it gets an id of ours (native widgets have none) as the mark,
-- then a mouse listener. Re-applied by every pass to the cells the engine hands over THIS frame, so a
-- rebuilt table is simply hooked again.

--- Switch. The default; the two older designs stay behind their own switches.
ui.EDIT_NUMBER_CELLS = true

-- THE WIDTH OF A NUMBER CELL (2026-11-18, measured): `setMinColWidth(0, 140)` on the table did NOT widen
-- it - the cell still reported `rect=... 10x17` and a name like "1Bis" was cut after "1B". The width is
-- the CELL's own, sized for the bare number the game put there. The size API this mod believed absent is
-- `api.gui.util.Size.new(w, h)` (Statistics++ calls `setMinimumSize(api.gui.util.Size.new(100, 25))`), so
-- each cell is now given a minimum width for its text, and the column follows the widest.
--
-- There is no text measurement in the API, so the width is estimated per character, generously: a cell
-- a little too wide costs a few pixels, one too narrow cuts the name. Capped, so a 48-character name
-- cannot push the window off screen; the full text is in the cell's tooltip.
local CELL_PX_PER_CHAR = 8
local CELL_PX_PADDING = 8
local CELL_MAX_WIDTH = 260
local CELL_HEIGHT = 17          -- measured: every Terminaux row cell reports a height of 17
local geomAfterRewrite = false
local NUMBER_ID_PREFIX = MY_ID_PREFIX .. "num."
local cellWidthSet = {}         -- mark id -> width last asked, so a cell is sized once per change

local editorsByWindow = {}       -- window id -> { id, box, label, field } (the engine reuses windows)
local editTarget = nil           -- { group, stationIdx, terminalIdx, number } being edited
local numbersReported = {}

local function numbersLog(key, text)
    if numbersReported[key] then return end
    numbersReported[key] = true
    debugPrint("[PlatformRenamer] numbers: " .. text)
end

--- Characters, not bytes: "·" and accented letters are two bytes in UTF-8.
local function charCount(s)
    return select(2, string.gsub(s, "[^\128-\191]", ""))
end

--- Give one vanilla number cell the width its text needs. Returns that width (0 when the size API is
--- not there). Asked only of a cell handed over this frame, and only when the width changes.
local function sizeCellToText(cell, text)
    local sizeNew = api.gui.util ~= nil and api.gui.util.Size ~= nil and api.gui.util.Size.new or nil
    if sizeNew == nil then
        numbersLog("nosize", "no api.gui.util.Size in this state - the number cells keep their width")
        return 0
    end
    local width = math.min(CELL_MAX_WIDTH, charCount(text) * CELL_PX_PER_CHAR + CELL_PX_PADDING)
    local id = widgetId(cell)
    if id ~= nil and cellWidthSet[id] == width then return width end
    local ok, err = pcall(function() cell:setMinimumSize(sizeNew(width, CELL_HEIGHT)) end)
    if not ok then
        numbersLog("sizefail", "a number cell refused setMinimumSize: " .. tostring(err))
        return 0
    end
    if id ~= nil then cellWidthSet[id] = width end
    return width
end

-- COLUMN 0 HAS A FIXED WIDTH, most likely (2026-11-18): neither the cell's minimum (`min=66` asked,
-- `rect=28` given) nor `setMinColWidth(0, ...)` nor 300 more pixels of window moved it. A fixed
-- `setColWidth` overrides every minimum - so the fixed width is the one to change. `getColWidth` (it is
-- in the binary's `Table` registration) says what the game had set, logged once before and once after.
local colReported = 0
local colZeroAsked = {}          -- tostring(table) -> width asked; only ever compared, never called
local colZeroOriginal = {}       -- tostring(table) -> the game's own column-0 width, read once

local function columnsText(owner, columns)
    local parts = {}
    for c = 0, (columns or 3) - 1 do
        parts[#parts + 1] = "c" .. tostring(c) .. "=" .. tostring(read(function() return owner:getColWidth(c) end))
    end
    return table.concat(parts, " ")
end

local function setColumnZero(owner, columns, width)
    local current = tonumber(read(function() return owner:getColWidth(0) end))
    if colReported == 0 then
        colReported = 1
        debugPrint("[PlatformRenamer] numbers: columns before: " .. columnsText(owner, columns))
    end
    -- Asked once per (table, width): `getColWidth` may report a laid-out width rather than the one
    -- asked for, and then comparing with it alone would re-ask on every pass.
    local key = tostring(owner)
    -- Never narrower than what the game set: its width also fits the "Quais" header.
    if colZeroOriginal[key] == nil then colZeroOriginal[key] = current or 0 end
    if width < colZeroOriginal[key] then width = colZeroOriginal[key] end
    if current ~= width and colZeroAsked[key] ~= width then
        colZeroAsked[key] = width
        local ok, err = pcall(function() owner:setColWidth(0, width) end)
        if not ok then
            numbersLog("colwidth", "setColWidth(0, " .. tostring(width) .. ") refused: " .. tostring(err))
        end
    elseif colReported == 1 then
        colReported = 2
        debugPrint("[PlatformRenamer] numbers: columns after: " .. columnsText(owner, columns))
    end
end


--- What the vanilla number cell reads: the number, then the name when there is one.
local function numberText(number, name)
    if name == nil or name == "" then return tostring(number) end
    return tostring(number) .. " · " .. name
end

-- THE EDITOR BAR (2026-11-29, trimmed 2026-12-03 at the user's request):
--
--     Renommer :                 [ Cliquez sur un numéro de quai...  ]
--     Quai 3 :                   [ Voie C                          ]
--     Renommage du quai 3...       [                                 ]   (only if it takes > 0.5 s)
--     ─────────────────────────────────────────────────────────────
--     (the vanilla Terminaux table, untouched)
--
-- Enter stores, Escape cancels, an emptied field clears the name. No buttons and no line names in the
-- caption any more: the user asked for both to go.
local EDITOR_FIELD_WIDTH = 220

local function idleCaption()
    return tr("PLATFORM_RENAMER_EDITOR_IDLE")
end

--- "Quai 3 :" - the platform alone.
local function openCaption(number)
    -- One text per language with the number in it: the word order and the colon differ
    -- ("Quai 3 :", "Platform 3:", "3番線:").
    return (string.gsub(tr("PLATFORM_RENAMER_EDITOR_OPEN"), "{x}", tostring(number)))
end

--- Write the caption only when it changes (one `setText` per change, not one per frame).
local function setCaption(ed, text)
    if ed == nil or ed.captionText == text then return end
    ed.captionText = text
    call(function() ed.label:setText(text) end)
end

------------------------------------------------------------
-- THE "RENAMING" NOTICE (2026-12-03)
------------------------------------------------------------
--
-- A rename is no longer instant: the engine half stores it, publishes it, and now also REBUILDS the
-- station so its signs carry the name (platform_renamer_signs.lua). The user asked for a confirmation
-- that the command was taken when that takes more than half a second: "Renommage du quai 3..." in the
-- caption, from 0.5 s after Enter until the GUI state receives names that contain the new one (through
-- `load`, see `adoptNames`). Under 0.5 s nothing is shown at all - no flicker for a fast rename.
--
-- Time is `os.clock()` (what 300+ calls in the installed mods use), with a frame count as the fallback
-- (30 frames ~ 0.5 s at 60 fps). `ui.clock` is a module field so the offline suite can drive it.
-- Never forever: with no confirmation after 15 s the notice goes and one line says so.
local RENAMING_NOTICE_AFTER = 0.5
local RENAMING_GIVE_UP_AFTER = 15
local FRAMES_PER_SECOND_FALLBACK = 60

ui.clock = function()
    local ok, t = pcall(os.clock)
    if ok and type(t) == "number" then return t end
    return nil
end

local pendingRename = nil   -- { group, key, name, number, since, frames, shown, confirmed }
local editorAliveId = nil   -- the editor id seen on the live page by the latest pass (editNumbers)

local function renamingCaption(number)
    return (string.gsub(tr("PLATFORM_RENAMER_RENAMING"), "{x}", tostring(number)))
end

--- Called by `adoptNames` (any state): do these names carry the pending rename?
local function confirmPendingRename(newNames)
    local p = pendingRename
    if p == nil or p.confirmed then return end
    local byStation = newNames[p.group]
    local got = byStation ~= nil and byStation[p.key] or nil
    if got == p.name then p.confirmed = true end
end

--- The editor of the window on screen, only if the latest pass saw it alive.
local function liveEditor()
    if announcedWindowId == nil then return nil end
    local ed = editorsByWindow[announcedWindowId]
    if ed == nil or ed.id ~= editorAliveId then return nil end
    return ed
end

--- From `guiUpdate`: show, keep, or take down the notice.
local function servicePendingRename()
    local p = pendingRename
    if p == nil then return end
    p.frames = p.frames + 1
    local now = ui.clock()
    local elapsed = (now ~= nil and p.since ~= nil) and (now - p.since)
        or (p.frames / FRAMES_PER_SECOND_FALLBACK)
    local ed = liveEditor()

    if p.confirmed or elapsed >= RENAMING_GIVE_UP_AFTER then
        pendingRename = nil
        if p.shown then
            if ed ~= nil and editTarget == nil then setCaption(ed, idleCaption()) end
            debugPrint("[PlatformRenamer] numbers: platform " .. tostring(p.number)
                .. (p.confirmed and (" renamed, confirmed after " .. string.format("%.1f", elapsed) .. " s")
                    or (" - no confirmation after " .. tostring(RENAMING_GIVE_UP_AFTER) .. " s, notice removed")))
        end
        return
    end
    -- Shown only while the bar is free: a player already renaming another platform keeps its caption.
    if elapsed >= RENAMING_NOTICE_AFTER and ed ~= nil and editTarget == nil then
        setCaption(ed, renamingCaption(p.number))
        p.shown = true
    end
end

local function closeEditor(ed)
    editTarget = nil
    call(function() ed.field:setText("", false) end)
    setCaption(ed, idleCaption())
end

--- Store `name` for the platform the editor was opened on (nil clears it).
local function storeFromEditor(ed, name)
    local target = editTarget
    if target == nil then return end
    if name ~= nil then
        name = name:gsub("^%s+", ""):gsub("%s+$", "")
        if name == "" then name = nil end
    end
    local before = nameOf(target.group, target.stationIdx, target.terminalIdx)
    if name ~= before then
        rememberName(target.group, target.stationIdx, target.terminalIdx, name)
        queueEdit(target.group, target.stationIdx, target.terminalIdx, name)
        pendingRename = {
            group = tostring(target.group),
            key = tostring(target.stationIdx) .. ":" .. tostring(target.terminalIdx),
            name = name,
            number = target.number,
            since = ui.clock(),
            frames = 0,
        }
        debugPrint("[PlatformRenamer] numbers: platform " .. tostring(target.number) .. " -> '"
            .. tostring(name) .. "'")
    end
    closeEditor(ed)
    -- The next guiUpdate runs a pass, which writes the new text into the vanilla cell.
    labelsDirty = true
end

--- Store what the editor holds (Enter).
local function commitEditor(ed)
    if editTarget == nil then
        -- Typed with nothing open: nothing to file it under. Cleared so it does not linger.
        call(function() ed.field:setText("", false) end)
        return
    end
    local typed = read(function() return ed.field:getText() end)
    storeFromEditor(ed, type(typed) == "string" and typed or "")
end

local function cancelEditor(ed)
    closeEditor(ed)
end

--- The bar: [caption] [field], then a separator line above the vanilla table.
--- Always visible: a hidden widget is still laid out, so hiding it would only leave a hole.
local function buildEditor()
    local box = keep(api.gui.comp.Component.new("PlatformRenamer::Editor"))
    local id = nextId("editor")
    call(function() box:setId(id) end)
    if widgetId(box) ~= id then return nil, "the editor does not keep its id" end
    local column = keep(api.gui.layout.BoxLayout.new("VERTICAL"))
    box:setLayout(column)  -- the one `setLayout` on this component, which we created

    local row = keep(api.gui.comp.Component.new("PlatformRenamer::EditorRow"))
    local rowLayout = keep(api.gui.layout.BoxLayout.new("HORIZONTAL"))
    row:setLayout(rowLayout)  -- the one `setLayout` on this one, which we created too

    local ed = { id = id, box = box }
    ed.captionText = idleCaption()
    ed.label = keep(api.gui.comp.TextView.new(ed.captionText))
    ed.field = keep(api.gui.comp.TextInputField.new(tr("PLATFORM_RENAMER_PICK")))
    call(function() ed.field:setMaxLength(MAX_NAME_LENGTH) end)
    call(function() ed.field:onEnter(function() commitEditor(ed) end) end)
    call(function() ed.field:onCancel(function() cancelEditor(ed) end) end)
    -- A field that does not change width with what it holds: the bar stays still while typing.
    local sizeNew = api.gui.util ~= nil and api.gui.util.Size ~= nil and api.gui.util.Size.new or nil
    if sizeNew ~= nil then
        call(function() ed.field:setMinimumSize(sizeNew(EDITOR_FIELD_WIDTH, CELL_HEIGHT + 4)) end)
    end

    rowLayout:addItem(ed.label)
    rowLayout:addItem(ed.field)
    column:addItem(row)
    -- `Component.new("HorizontalLine")` is the separator the Timetables port draws (in-game proven).
    local line = keep(read(function() return api.gui.comp.Component.new("HorizontalLine") end))
    if line ~= nil then call(function() column:addItem(line) end) end
    return ed
end

--- Open the editor on one platform: caption, current name selected, focus.
local function openEditor(ed, entity, number, stationIdx, terminalIdx)
    editTarget = { group = entity, stationIdx = stationIdx, terminalIdx = terminalIdx, number = number }
    setCaption(ed, openCaption(number))
    call(function() ed.field:setText(nameOf(entity, stationIdx, terminalIdx) or "", false) end)
    call(function() ed.field:selectAll() end)
    call(function() ed.field:setFocus() end)
end

--- Make one vanilla number cell clickable. Called only on a cell handed over this frame, once per
--- widget (the id is the mark). A refusal costs the click on that cell, never the table.
local function hookNumberCell(cell, entity)
    local id = widgetId(cell)
    if type(id) == "string" and string.sub(id, 1, #NUMBER_ID_PREFIX) == NUMBER_ID_PREFIX then return end
    local markId = nextId("num")
    call(function() cell:setId(markId) end)
    call(function() cell:setTooltip(tr("PLATFORM_RENAMER_CLICK_TO_RENAME")) end)
    local ok, err = pcall(function()
        cell:setMouseListener(function(event)
            if event ~= nil and event.type == 2 then
                -- The cell is alive: it is the one receiving the event. Its CURRENT text says which
                -- platform it is, so a renumbered row can never edit the wrong one.
                local number = platformNumberOf(cell)
                local stationIdx, terminalIdx = nil, nil
                if number ~= nil then stationIdx, terminalIdx = pairOfFlatNumber(entity, number) end
                local ed = announcedWindowId ~= nil and editorsByWindow[announcedWindowId] or nil
                if ed ~= nil and stationIdx ~= nil then
                    openEditor(ed, entity, number, stationIdx, terminalIdx)
                end
            end
            return true
        end)
    end)
    numbersLog(ok and "hook" or "hookfail", ok and "vanilla number cells take a click listener"
        or ("a vanilla number cell refused a click listener: " .. tostring(err)))
end

--- One pass: editor present, column wide enough, every number cell hooked and showing its name.
------------------------------------------------------------
-- TRAINS AND SHIPS ONLY (2026-12-03, the user's rule)
------------------------------------------------------------
--
-- The Terminaux tab exists for every station: bus, tram, truck, airport. The mod only belongs on
-- train and ship stations, so a group gets the editor only if one of its stations carries RAIL or
-- WATER. How a station's carriers are read is Advanced Statistics' (`script/data/station.lua`):
-- `game.interface.getEntity(station).carriers` = { RAIL = true, ... } - and ITS warning too: that
-- call CRASHES the game (natively, no pcall helps) on some stations, combined Freestyle ones among
-- them, which are told apart by having no NAME component. Those are never asked; for them, and when
-- `getEntity` gives no carriers, the station's construction file name decides instead
-- (`station/rail/...`, `.../train...`, `.../water/...`, ships, harbours, ports).
local CARRIERS_ALLOWED = { RAIL = true, WATER = true }
local allowedByGroup = {}        -- group entity -> true / false, for the session

local function fileNameSaysAllowed(stationEntity)
    local conId = read(function()
        return api.engine.system.streetConnectorSystem.getConstructionEntityForStation(stationEntity)
    end)
    if type(conId) ~= "number" or conId <= 0 then return nil end
    local con = read(function() return api.engine.getComponent(conId, api.type.ComponentType.CONSTRUCTION) end)
    local fileName = con ~= nil and read(function() return tostring(con.fileName) end) or nil
    if type(fileName) ~= "string" then return nil end
    local f = string.lower(fileName)
    for _, word in ipairs({ "/rail/", "train", "water", "ship", "harbo", "/port" }) do
        if string.find(f, word, 1, true) ~= nil then return true, fileName end
    end
    return false, fileName
end

--- Does this station group belong to a train or ship station? Asked once per group per session.
local function groupAllowed(groupEntity)
    local cached = allowedByGroup[groupEntity]
    if cached ~= nil then return cached end
    local group = read(function()
        return api.engine.getComponent(groupEntity, api.type.ComponentType.STATION_GROUP)
    end)
    local seen, allowed = {}, false
    for _, stationEntity in ipairs(toArray(group ~= nil and group.stations or nil)) do
        local carriers = nil
        local hasName = read(function()
            return api.engine.getComponent(stationEntity, api.type.ComponentType.NAME)
        end) ~= nil
        if hasName then
            local info = read(function() return game.interface.getEntity(stationEntity) end)
            carriers = type(info) == "table" and type(info.carriers) == "table" and info.carriers or nil
        end
        if carriers ~= nil then
            for carrier, on in pairs(carriers) do
                if on then
                    seen[#seen + 1] = tostring(carrier)
                    if CARRIERS_ALLOWED[tostring(carrier)] then allowed = true end
                end
            end
        else
            local byFile, fileName = fileNameSaysAllowed(stationEntity)
            seen[#seen + 1] = "file " .. tostring(fileName)
            if byFile then allowed = true end
        end
    end
    allowedByGroup[groupEntity] = allowed
    debugPrint("[PlatformRenamer] numbers: group " .. tostring(groupEntity) .. " ("
        .. table.concat(seen, ", ") .. ") -> " .. (allowed and "train/ship station, editable"
            or "not a train or ship station, left alone"))
    return allowed
end

local function editNumbers(window, entity, quiet, resync)
    aliveIds = {}
    injected = {}
    editorAliveId = nil   -- re-proven below, from the live page, or the notice writes nowhere
    -- Bus, tram, truck and air stations keep the game's tab exactly as it is.
    if not groupAllowed(entity) then return true end
    local page = terminalsPage(window)
    if page == nil then return true end
    local grid, columns, owner = terminalsGrid(page)
    if grid == nil or owner == nil then return true end
    local count = tonumber(read(function() return grid:getNumItems() end))
    if count == nil or count < columns then return true end   -- not filled yet

    local pageLayout = read(function() return page:getLayout() end)
    if pageLayout == nil then return false end

    -- The editor: found again by id on the live page, built once per window otherwise.
    local ed = announcedWindowId ~= nil and editorsByWindow[announcedWindowId] or nil
    local alive = false
    if ed ~= nil then
        for _, id in ipairs(ourIdsIn(pageLayout, {})) do
            if id == ed.id then alive = true end
        end
    end
    if not alive then
        local why
        ed, why = buildEditor()
        if ed == nil then numbersLog("editor", "no editor (" .. tostring(why) .. ")"); return false end
        local how = "insertItem(item, 0)"
        if not pcall(function() return pageLayout:insertItem(ed.box, 0) end) then
            how = "addItem"
            if not pcall(function() return pageLayout:addItem(ed.box) end) then
                numbersLog("place", "the page refused the editor")
                return false
            end
        end
        if announcedWindowId ~= nil then editorsByWindow[announcedWindowId] = ed end
        editTarget = nil
        debugPrint("[PlatformRenamer] numbers: editor placed via " .. how)
    end
    editorAliveId = ed.id

    local rows = tonumber(read(function() return owner:getNumRows() end)) or math.floor(count / columns)
    local written, widest, firstNamed = 0, 0, nil
    for row = 0, rows - 1 do
        local cell = read(function() return grid:getItem(row * columns) end)
        if cell == nil then break end
        local number = platformNumberOf(cell)
        local stationIdx, terminalIdx = nil, nil
        if number ~= nil then stationIdx, terminalIdx = pairOfFlatNumber(entity, number) end
        if stationIdx ~= nil then
            hookNumberCell(cell, entity)
            local name = nameOf(entity, stationIdx, terminalIdx)
            local want = numberText(number, name)
            if widgetText(cell) ~= want then
                if pcall(function() cell:setText(want) end) then written = written + 1 end
                -- The full text in the tooltip: a capped cell can still cut a very long name.
                call(function()
                    cell:setTooltip(want .. " - " .. tr("PLATFORM_RENAMER_CLICK_TO_RENAME"))
                end)
            end
            local width = sizeCellToText(cell, want)
            if width > widest then widest = width end
            if name ~= nil and firstNamed == nil then firstNamed = cell end
        end
    end

    -- The column follows its longest text, asked of the TABLE (`owner`) every pass (a rebuild resets
    -- it). A table with no name keeps the game's own narrow column.
    if widest > 0 then
        call(function() owner:setMinColWidth(0, widest) end)
        -- The FIXED width only when a name needs it: a station without names keeps the game's column.
        if firstNamed ~= nil then setColumnZero(owner, columns, widest) end
    end

    if written > 0 then
        debugPrint("[PlatformRenamer] numbers: " .. tostring(written) .. " number cell(s) rewritten"
            .. ", column at least " .. tostring(widest) .. " px")
        geomAfterRewrite = true
    elseif geomAfterRewrite and firstNamed ~= nil and not numbersReported["geomNamed"] then
        -- One pass AFTER a rewrite, once per session: the layout has run, so this is what the engine
        -- really gave a named cell - the measurement that says whether the sizing took.
        numbersReported["geomNamed"] = true
        debugPrint("[PlatformRenamer] numbers: geom named cell '" .. tostring(widgetText(firstNamed))
            .. "' " .. geometryText(firstNamed))
    end
    if not quiet and not numbersReported["geom"] then
        numbersReported["geom"] = true
        debugPrint("[PlatformRenamer] numbers: geom first number cell "
            .. geometryText(read(function() return grid:getItem(0) end)))
    end
    return true
end

--- The pass a station window gets: editable numbers by default, then the replacement, then the
--- injection - each one falling back to the next if it is refused.
local editFailed = false
local function servePage(window, entity, quiet, resync)
    if ui.EDIT_NUMBER_CELLS and not editFailed then
        local ok, handled = pcall(editNumbers, window, entity, quiet, resync)
        if ok and handled then return end
        editFailed = true
        debugPrint("[PlatformRenamer] numbers: falling back to the injection for this session"
            .. (ok and "" or (" (error: " .. tostring(handled) .. ")")))
        injectRenameFields(window, entity, quiet, resync)
        return
    end
    injectRenameFields(window, entity, quiet, resync)
end

--- Serve the announced window, from `guiUpdate` - the only hook where `api.gui` and
--- `game.interface` are both alive.
---
--- The engine announces a window BEFORE its content exists: verified in game 2026-10-16, where the
--- Terminaux table was still empty at frame 30 and held its 9 rows at frame 120. So the window is
--- served twice, then kept alive by a slower pass - the table belongs to the engine and is rebuilt
--- when the station's data changes, which would otherwise take the fields with it.
local function serviceWindow()
    if announcedWindowId == nil then
        labelsDirty = false   -- no field on screen; the next window is built with the current names
        return
    end
    windowFrame = windowFrame + 1

    local lookIndex = nil
    for i, at in ipairs(WINDOW_LOOK_AT) do
        if windowFrame == at then lookIndex = i end
    end
    local lastLook = WINDOW_LOOK_AT[#WINDOW_LOOK_AT]
    -- New names force a pass now: the re-sync may only write into fields this very frame has seen alive.
    local every = (ui.EDIT_NUMBER_CELLS and not editFailed) and NUMBERS_REFRESH_EVERY
        or WINDOW_MAINTAIN_EVERY
    local maintain = lookIndex == nil and ((windowFrame > lastLook
        and ((windowFrame - lastLook) % every) == 0) or labelsDirty)
    if lookIndex == nil and not maintain then return end
    if lookIndex ~= nil then windowAttempts = windowAttempts + 1 end

    local entity = announcedEntity
    -- `getComponent` IS NOT A LIVENESS TEST for a positive dead id: it throws a catchable error for a
    -- NEGATIVE id, but for an id the engine has destroyed it can fault instead - and then the process
    -- dies INSIDE the `read`, with no Lua error and no log line (established on this engine during the
    -- Timetables crash hunt, 2026-11-13: a minidump one line after the refill started, no error). A
    -- station group can go away while its window is still up, so `entityExists` answers first.
    local isStationGroup = false
    if type(entity) == "number" and entity > 0
        and read(function() return api.engine.entityExists(entity) end) == true then
        isStationGroup = read(function()
            return api.engine.getComponent(entity, api.type.ComponentType.STATION_GROUP)
        end) ~= nil
    end

    -- The names are wanted exactly when a station window is in front of the player - and ONCE per
    -- window: the second look must not ask a second time (found by tests/probe_check.lua).
    if isStationGroup and not askedThisWindow then
        askedThisWindow = true
        namesWanted = true
    end

    local window = api.gui.util.getById(announcedWindowId)
    if window == nil then
        -- An announcement can arrive before the widget is reachable: the later look gets its chance.
        if lookIndex ~= nil then
            debugPrint("[PlatformRenamer] window '" .. announcedWindowId .. "' not reachable on look "
                .. tostring(lookIndex) .. " (getById nil)")
        end
        if windowAttempts >= #WINDOW_LOOK_AT then
            debugPrint("[PlatformRenamer] window '" .. announcedWindowId
                .. "' never became reachable - dropped")
            announcedWindowId = nil
        end
        return
    end

    if lookIndex ~= nil then
        windowLook = lookIndex
        debugPrint("[PlatformRenamer] window '" .. announcedWindowId
            .. "' look " .. tostring(lookIndex) .. " of " .. tostring(#WINDOW_LOOK_AT)
            .. ": entity=" .. tostring(entity)
            .. " stationGroup=" .. tostring(isStationGroup)
            .. " entityName='" .. tostring(entityName(entity) or "") .. "'"
            .. " class=" .. tostring(widgetName(window) or "?"))
        if DEBUG_DUMP then dumpNative(window, 0, 8, { left = 900, seen = {} }) end
    end

    if not isStationGroup then
        -- A vehicle or a building window: the second look is the last one it gets.
        if lookIndex == #WINDOW_LOOK_AT then
            debugPrint("[PlatformRenamer] window '" .. announcedWindowId
                .. "' is not a station window - ignored")
            announcedWindowId = nil
        end
        return
    end

    -- Quiet on the first look (the table is still empty then, which is expected) and on the
    -- maintenance pass (nothing new is the normal case).
    servePage(window, entity, lookIndex ~= #WINDOW_LOOK_AT, labelsDirty)

    -- Same frame as the pass: `injected` holds exactly the fields the live tree showed just now.
    if labelsDirty then
        labelsDirty = false
        refreshLabels()
    end
end

--- Fire the name query, but only from `guiUpdate`: `game.interface.*` exists there and nowhere else,
--- so `guiHandleEvent` may only raise the flag.
local function serviceNameRequest()
    if not namesWanted then return end
    namesWanted = false
    servedRequests = servedRequests + 1
    debugPrint("[PlatformRenamer] asking the engine half for names (request "
        .. tostring(servedRequests) .. ")")
    requestNames()
end

--- A widget that says it is not shown (a native widget may refuse to answer: then it counts as shown).
local function isHidden(item)
    local ok, visible = pcall(function() return item:isVisible() end)
    return ok and visible == false
end

------------------------------------------------------------
-- THE LINE MANAGER'S TERMINAL COLUMN (2026-12-07)
------------------------------------------------------------
--
-- "Assistant de gestion de ligne": each stop of the line is a row of its table, and the platform is
-- picked in a ComboBox whose button shows the flat platform number ("4" for Nuremberg). The user wants
-- the name there instead, when the platform has one.
--
-- Read in game by probe v3 (stdout.txt 9846-9907):
--   * the window has NO id; the toolbar button `menu.lineManager` (ToggleButton, event
--     `toggleButton.toggle`) opens it. It is one of the 50 children of mainView[2]/[0]/[0].
--   * mainView/.../Window/.../Table/ScrollArea/content = one item per cell, 8 per stop:
--       cell 0 = CComponent > TextView "1" (the stop number), cell 3 = CComponent > ComboBox
--       (`getCurrentIndex()` 0-based, `getNumItems()` = the station's platform count), whose button
--       shows the number in ComboBox/Button/.../TextView.
--   * flat number = index + 1, the game's own numbering (`line_manager_panel.tl:99-131`, ported in
--     timetable_util.flatPlatformNumber) - the one `pairOfFlatNumber` inverts.
-- The station of a row is told by its name (a text cell just before the ComboBox), looked up among
-- the groups that HAVE a name: only those can need a rewrite. Two named groups with the same name are
-- left alone (ambiguous).
--
-- Only the button's text changes. The open list keeps its digits: the engine draws it from the items
-- (`UI::ComboBox::HandlePopupChange`), and the Lua side of a ComboBox has no item text setter and no
-- clear/remove (`addItem`, `getCurrentIndex`, `getNumItems`, `setSelected`, `onIndexChanged` - read
-- out of TransportFever2.exe, 2026-12-07). The 3D labels over the platforms are engine-drawn too.
-- The engine resets that text when the player picks another platform: the next pass rewrites it.
-- The table is never kept between passes (an engine widget held across frames can be destroyed under
-- us): its PATH of child indices is, and is checked again every pass.
-- One table, not locals: the main chunk of this file is at Lua's 200-local limit.
local LM = {
    LM_EVERY_FRAMES = 20, LM_SEARCH_EVERY_FRAMES = 120,
    lmFrames = 0, lmPath = nil, lmLastSearch = -100000, lmReported = {}, lmRewriteLines = 0,
}

function LM.lmLog(key, text)
    if LM.lmReported[key] then return end
    LM.lmReported[key] = true
    debugPrint("[PlatformRenamer] lines: " .. text)
end

--- Is the line manager open? Its toolbar button says so (isSelected/getSelected/isChecked).
function LM.lineManagerOpen()
    local okB, button = pcall(function() return api.gui.util.getById("menu.lineManager") end)
    if not okB or button == nil then return false end
    for _, getter in ipairs({ "isSelected", "getSelected", "isChecked" }) do
        local ok, v = pcall(function() return button[getter](button) end)
        if ok and type(v) == "boolean" then return v end
    end
    return false
end

function LM.comboOf(cell)
    if cell == nil then return nil end
    if widgetClass(cell) == "sol.UI::ComboBox*" then return cell end
    for _, child in ipairs(widgetChildren(cell)) do
        if widgetClass(child) == "sol.UI::ComboBox*" then return child end
    end
    return nil
end

--- The flat cell list of a Table (one item per cell, as in the Terminaux tab).
function LM.tableCells(tbl)
    local scroll = findByClass(tbl, "sol.UI::ScrollArea*", 0, 3, { left = 40 })
    local content = scroll ~= nil and read(function() return scroll:getContent() end) or nil
    local grid = content ~= nil and asLayout(content) or nil
    if grid == nil then return nil end
    local n = tonumber(read(function() return grid:getNumItems() end)) or 0
    local cells = {}
    for i = 0, math.min(n, 4000) - 1 do
        local cell = read(function() return grid:getItem(i) end)
        if cell == nil then break end
        cells[#cells + 1] = cell
    end
    return cells
end

function LM.cellsHaveCombo(cells)
    if cells == nil then return false end
    for _, cell in ipairs(cells) do
        if LM.comboOf(cell) ~= nil then return true end
    end
    return false
end

function LM.followPath(root, path)
    local item = root
    for _, i in ipairs(path) do
        item = widgetChildren(item)[i]
        if item == nil then return nil end
    end
    return item
end

--- The stops table: the visible Table holding ComboBoxes, station windows left out. Returns it and
--- its path of child indices from `root`.
function LM.findStopsTable(root)
    local budget = { left = 6000 }
    local function walk(item, depth, path)
        if item == nil or depth > 40 or budget.left <= 0 then return nil end
        if depth > 0 and isHidden(item) then return nil end
        budget.left = budget.left - 1
        local id = widgetId(item)
        if type(id) == "string" then
            if string.sub(id, 1, #MY_ID_PREFIX) == MY_ID_PREFIX then return nil end
            if string.find(id, "temp.view.entity_", 1, true) == 1 then return nil end
        end
        if widgetClass(item) == "sol.UI::Table*" and LM.cellsHaveCombo(LM.tableCells(item)) then
            return item, path
        end
        for i, child in ipairs(widgetChildren(item)) do
            local childPath = { table.unpack(path) }
            childPath[#childPath + 1] = i
            local found, foundPath = walk(child, depth + 1, childPath)
            if found ~= nil then return found, foundPath end
        end
        return nil
    end
    return walk(root, 0, {})
end

--- name -> group entity, for the groups that carry at least one platform name (false: ambiguous).
function LM.namedGroupsByName()
    local out = {}
    for groupKey in pairs(names) do
        local group = tonumber(groupKey)
        local name = group ~= nil and entityName(group) or nil
        if name ~= nil then
            if out[name] == nil then out[name] = group else out[name] = false end
        end
    end
    return out
end

--- The text a stop row shows for its station: the nearest text before the ComboBox that is not a
--- bare number (cell 0 is the stop number).
function LM.stopStationName(cells, comboIndex)
    for back = 1, 3 do
        local cell = cells[comboIndex - back]
        if cell == nil then break end
        local text = textInside(cell)
        if type(text) == "string" and text ~= "" and not string.match(text, "^%s*%d+%s*$") then
            return text
        end
    end
    return nil
end

--- The Button of a ComboBox: what shows the current choice (in game a ComboBox holds nothing else).
function LM.buttonOf(combo)
    for _, child in ipairs(widgetChildren(combo)) do
        if widgetClass(child) == "sol.UI::Button*" then return child end
    end
    return nil
end

--- Rewrite the platform shown by every stop's ComboBox. Returns the number of texts written.
function LM.rewriteStops(cells)
    if cells == nil then return 0 end
    local groups = nil
    local written, rows = 0, 0
    for i, cell in ipairs(cells) do
        local combo = LM.comboOf(cell)
        if combo ~= nil then
            rows = rows + 1
            local idx = tonumber(read(function() return combo:getCurrentIndex() end))
            -- The label is looked for under the BUTTON only, never elsewhere in the combo.
            local button = LM.buttonOf(combo)
            local label = findByClass(button or combo, "sol.UI::TextView*", 0, 8, { left = 40 })
            local stationName = LM.stopStationName(cells, i)
            if groups == nil then groups = LM.namedGroupsByName() end
            local group = stationName ~= nil and groups[stationName] or nil
            if idx ~= nil and idx >= 0 and label ~= nil then
                local flat = idx + 1
                local want = tostring(flat)
                if group then
                    local s, t = pairOfFlatNumber(group, flat)
                    local name = s ~= nil and nameOf(group, s, t) or nil
                    if name ~= nil then want = name end
                end
                if widgetText(label) ~= want then
                    if pcall(function() label:setText(want) end) then written = written + 1 end
                end
            end
        end
    end
    if rows > 0 then LM.lmLog("rows", tostring(rows) .. " stop row(s) found in the line manager") end
    return written
end

function LM.serviceLineManager()
    LM.lmFrames = LM.lmFrames + 1
    if LM.lmFrames % LM.LM_EVERY_FRAMES ~= 0 then return end
    if api == nil or api.gui == nil or api.gui.util == nil then return end
    if not LM.lineManagerOpen() then LM.lmPath = nil; return end
    local okMv, root = pcall(function() return api.gui.util.getById("mainView") end)
    if not okMv or root == nil then return end

    -- The cells are read once per pass: the check that the path still leads to the stops table and
    -- the rewrite share them.
    local tbl, cells = nil, nil
    if LM.lmPath ~= nil then
        local candidate = LM.followPath(root, LM.lmPath)
        if candidate ~= nil and widgetClass(candidate) == "sol.UI::Table*" and not isHidden(candidate) then
            cells = LM.tableCells(candidate)
            if LM.cellsHaveCombo(cells) then tbl = candidate end
        end
        if tbl == nil then LM.lmPath = nil; cells = nil end
    end
    if tbl == nil then
        if LM.lmFrames - LM.lmLastSearch < LM.LM_SEARCH_EVERY_FRAMES then return end
        LM.lmLastSearch = LM.lmFrames
        local path
        tbl, path = LM.findStopsTable(root)
        if tbl == nil then LM.lmLog("notable", "line manager open, but no stops table with platform pickers found"); return end
        LM.lmPath = path
        LM.lmLog("found", "stops table found (path of " .. tostring(#path) .. " step(s))")
    end
    local written = LM.rewriteStops(cells or LM.tableCells(tbl))
    if written > 0 and LM.lmRewriteLines < 10 then
        LM.lmRewriteLines = LM.lmRewriteLines + 1
        debugPrint("[PlatformRenamer] lines: " .. tostring(written) .. " platform picker(s) rewritten"
            .. (LM.lmRewriteLines == 10 and " (further rewrites not logged)" or ""))
    end
end

------------------------------------------------------------
-- HOOKS
------------------------------------------------------------

function ui.guiUpdate()
    call(serviceWindow)
    call(serviceNameRequest)
    call(flushEdits)
    call(servicePendingRename)
    call(LM.serviceLineManager)
end

--- The engine's own GUI event channel - NOT the same as `handleEvent` below, which carries this
--- mod's event channel. Here `id` is a WIDGET id and `name` is what happened to it: `idAdded`,
--- `button.click`, `select`, `visibilityChange`... `ResizeFever_1` does all its window work from
--- this hook, so it runs where the gui API is alive.
---
--- Only state is recorded here. The window is read, and the fields are injected, in `guiUpdate` -
--- where `game.interface.*` and `api.gui` are documented to exist.
function ui.guiHandleEvent(id, name, param)
    if type(id) ~= "string" then return end

    -- A window that is gone takes its fields with it: the list must not outlive the widgets, or the
    -- next publish would write into destroyed components.
    if announcedWindowId ~= nil and id == announcedWindowId
        and (name == "idRemoved" or name == "window.close") then
        debugPrint("[PlatformRenamer] vanilla window closed: " .. id .. ", dropping "
            .. tostring(#injected) .. " field(s)")
        injected = {}
        announcedWindowId = nil
        announcedEntity = nil
        return
    end

    if not isEntityWindowId(id) then return end

    -- Everything else the engine sends for that window is worth three lines and no more: the event
    -- names are how a tab switch or a rebuild would announce itself.
    if announcedWindowId ~= nil and string.find(id, announcedWindowId, 1, true) ~= nil then
        local seen = eventSeen[name] or 0
        if seen < 3 then
            eventSeen[name] = seen + 1
            debugPrint("[PlatformRenamer] window event id=" .. id .. " name=" .. tostring(name)
                .. " param=" .. tostring(param) .. " (" .. type(param) .. ")")
        end
    end

    if name ~= "idAdded" then return end

    -- A new `idAdded` means a NEW window on that id (the engine reuses it), so every trace of the
    -- previous one is stale: the fields are gone with it, and the looks start over.
    announcedWindowId = id
    announcedEntity = entityOfWindowId(id)
    windowFrame = 0
    windowLook = 0
    windowAttempts = 0
    askedThisWindow = false
    injected = {}
    testRowAdded = false
    -- Evidence for the persistence question too: what the UI half already holds at the moment a
    -- station window opens.
    debugPrint("[PlatformRenamer] vanilla window announced: " .. id .. " (entity "
        .. tostring(announcedEntity) .. "), " .. tostring(namesCount) .. " name(s) in hand")
end

--- Adopt a set of names, once per revision. Plain copy: the table goes back out through `save`.
local function adoptNames(revision, newNames, source)
    if revision == namesRevision then return end
    namesRevision = revision
    local copy, n = {}, 0
    for groupKey, byStation in pairs(type(newNames) == "table" and newNames or {}) do
        if type(byStation) == "table" then
            local c = {}
            for k, v in pairs(byStation) do
                c[tostring(k)] = tostring(v)
                n = n + 1
            end
            copy[tostring(groupKey)] = c
        end
    end
    names = copy
    -- A rename waiting for its confirmation gets it here: these names come from the engine half.
    confirmPendingRename(copy)
    if n ~= namesCount then
        -- Evidence: this says whether the UI half is holding what the engine actually has - and the
        -- source says WHICH Lua state it is (`event` = engine state, `load` = GUI state).
        debugPrint("[PlatformRenamer] ui: adopted " .. tostring(n) .. " name(s) via " .. source
            .. (hasGui() and " (GUI state)" or " (engine state)"))
    end
    namesCount = n
    -- The cells in the Terminaux tab are re-synced on the NEXT guiUpdate, right after a pass has re-read
    -- which ones are alive. Never from here - writing into widgets held since an earlier frame is how
    -- a rebuilt table crashed the client (2026-11-13).
    labelsDirty = true
end

-- HOW THE NAMES REACH THE WINDOW (2026-11-18, the reload bug).
--
-- A game script runs in TWO Lua states, and `handleEvent` - where the engine's publish arrives - runs
-- in the ENGINE one only. So the names were adopted (`ui: adopted 12 name(s)` in stdout) by the copy of
-- this script that has no GUI, while the copy that draws the window opened it with
-- `0 name(s) in hand`. A name typed in the window showed only because the GUI copy remembers what it
-- sends; after a reload there was nothing to remember, and every cell went back to its bare number.
--
-- TPF2's own channel from the engine state to the GUI state is the script's state: what `save()`
-- returns in the engine state is handed to `load()` in the GUI state - which is why the engine calls
-- `load` thousands of times. So the engine copy now returns the names it adopted, and the GUI copy
-- adopts them in `load`, once per revision.

function ui.handleEvent(src, id, name, param)
    -- The engine publishes {"PlatformRenamer/PlatformNames", { revision = n, names = {...} }}.
    if (id == "PlatformRenamer/PlatformNames" or name == "PlatformRenamer/PlatformNames")
        and type(param) == "table" then
        adoptNames(tonumber(param.revision) or -1, param.names, "event")
    end
end

function ui.save()
    -- Plain strings and tables only: this goes into the savegame too, and a userdata in there makes
    -- the serialiser throw on the next load.
    return { revision = namesRevision, names = names }
end

function ui.load(loadedState)
    -- Called thousands of times: one number comparison when nothing changed.
    if type(loadedState) ~= "table" or type(loadedState.names) ~= "table" then return end
    adoptNames(tonumber(loadedState.revision) or -1, loadedState.names, "load")
end

function ui.namedCount()
    return namesCount
end

return ui
