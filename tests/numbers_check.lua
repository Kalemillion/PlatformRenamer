--[[
tests/numbers_check.lua - EDITABLE NUMBERS, the default since 2026-11-18.

The vanilla Terminaux table is left entirely alone (its waiting counts, its pool row with the station
icon and passenger counter), and only its "Quais" column changes:
  * the number cell READS the name ("3 · Voie A"), and its column is widened on the TABLE;
  * a click on the number opens one shared editor at the top of the tab; Enter stores the name;
  * passes are idempotent (one editor, one listener per cell), a rebuilt table is hooked again, a
    reopened window gets no second editor;
  * nothing is hidden, removed or added inside the engine's table.

The fake window below is the one of tests/replace_check.lua (generated from it, with the two members
this mode needs: `setMouseListener` / `setTooltip` on every widget and `setMinColWidth` on the table).

Run it from the mod root:   lua tests/numbers_check.lua
]]

local log = {}
debugPrint = function(text) log[#log + 1] = tostring(text) end
local sent = {}

------------------------------------------------------------
-- FAKE WIDGETS
------------------------------------------------------------

local cellRoom   -- set once the fake window exists (below)
local function base(class, props)
    local w = props or {}
    w.class = class
    w.id = w.id or ""
    if w.visible == nil then w.visible = true end
    function w:getId() return self.id end
    function w:setId(id) self.id = id end
    function w:getName() return self.name or "" end
    function w:getText() return self.text end
    function w:setText(t) self.text = t end
    function w:getContent() return self.content end
    function w:getLayout() return self.layout end
    function w:getNumTabs() error("not a TabWidget") end
    function w:setVisible(v) self.visible = v end
    function w:isVisible() return self.visible end
    function w:setMaximumSize(s) self.maxSize = s end
    --- `api.gui.util.Size` objects only: the mod's older calls aimed at `api.gui.Size`, which is nil.
    function w:setMinimumSize(s)
        if type(s) ~= "table" or s.w == nil then error("expected api.gui.util.Size") end
        self.minSize = s
    end
    function w:calcMinimumSize() return { x = 0, y = 0 } end
    function w:getContentRect()
        local want = self.minSize and self.minSize.w or 10
        local room = cellRoom ~= nil and cellRoom() or want
        return { x = 0, y = 0, w = math.min(want, room), h = 17 }
    end
    function w:setTooltip(t) self.tooltip = t end
    function w:setEnabled(e) self.enabled = e end
    --- ONE listener per widget, as in game (`CComponent::SetMouseListener` asserts on a second one).
    function w:setMouseListener(fn)
        if self.mouse ~= nil then error("Assertion '!m_eventData->mouseListener' failed") end
        self.mouse = fn
    end
    return setmetatable(w, { __name = class })
end

local function layout(items, where)
    local l = { items = items, where = where }
    function l:getId() return "" end
    function l:getName() return "" end
    function l:getNumItems() return #self.items end
    function l:getItem(i) return self.items[i + 1] end
    function l:addItem(item) self.items[#self.items + 1] = item end
    function l:insertItem(item, index)
        if type(index) ~= "number" or type(item) ~= "table" then
            error("bad argument into 'void(UI::CComponent*, int)'")   -- item FIRST, then the index
        end
        table.insert(self.items, index + 1, item)
    end
    return setmetatable(l, { __name = "sol.UI::CBoxLayout*" })
end

local function textView(text) return base("sol.UI::TextView*", { text = text }) end

-- the vanilla row cell that shows "0/79": a box holding a TextView (and, in game, an icon)
local function waitingCell(text)
    local holder = { textView(text) }
    local c = base("sol.UI::CComponent*", { name = "wrap" })
    c.layout = layout(holder, "row cell")
    return c, holder[1]
end

--- The vanilla Terminaux table: Table -> ScrollArea -> content (one item per cell).
local insertRowCalls = 0
local function vanillaTable(cells)
    local content = base("sol.UI::Table*", { name = "Table::Content" })
    content.layout = layout(cells, "grid")
    function content:getNumCols() return 3 end
    function content:getNumRows() return math.floor(#cells / 3) end
    function content:insertRow() insertRowCalls = insertRowCalls + 1 end
    function content:deleteRows() insertRowCalls = insertRowCalls + 1 end
    function content:getItem(i) return cells[i + 1] end
    function content:setMinColWidth(i, w) self.colMin = self.colMin or {}; self.colMin[i] = w end
    --- THE GAME'S FIXED COLUMN 0 (the model the in-game runs support): 28 px until someone calls
    --- `setColWidth(0, ...)`. Neither a cell minimum, nor `setMinColWidth`, nor a wider window moves it.
    content.colWidth = { [0] = 28 }
    function content:getColWidth(i) return self.colWidth[i] end
    function content:setColWidth(i, w)
        if type(i) ~= "number" or type(w) ~= "number" then error("setColWidth expects (int, int)") end
        self.colWidth[i] = w
        self.setColWidthCalls = (self.setColWidthCalls or 0) + 1
        col0Width = self.colWidth[0]
    end
    col0Width = content.colWidth[0]
    local scroll = base("sol.UI::ScrollArea*", { name = "ScrollArea", content = content })
    local outer = base("sol.UI::Table*", { name = "Table" })
    outer.layout = layout({ scroll })
    function outer:getNumCols() return 1 end
    return outer
end

local function platformRows(spec)
    local cells, waits = {}, {}
    for _, r in ipairs(spec) do
        cells[#cells + 1] = r.pool and base("sol.UI::ImageView*", { name = "PoolIcon", text = "" })
            or textView(tostring(r.n))
        local wc, wt = waitingCell(r.w)
        cells[#cells + 1] = wc
        waits[#waits + 1] = wt
        cells[#cells + 1] = base("sol.UI::CComponent*", { name = "LinesComp" })
    end
    return cells, waits
end

-- our own widgets
local created = { tables = {}, labels = {}, inputs = {}, deleteAll = 0 }

local function ourTable(cols)
    local t = base("sol.UI::Table*", { cols = cols, rows = {} })
    t.layout = layout({}, "our table")
    function t:addRow(row)
        if #row ~= self.cols then error("a row needs exactly " .. self.cols .. " cells") end
        self.rows[#self.rows + 1] = row
        for _, c in ipairs(row) do self.layout.items[#self.layout.items + 1] = c end
    end
    function t:setHeader(h) self.header = h end
    function t:deleteAll() self.rows = {}; self.layout.items = {}; created.deleteAll = created.deleteAll + 1 end
    function t:setColWidth() end
    function t:getNumRows() return #self.rows end
    if cols == 4 then created.tables[#created.tables + 1] = t end
    return t
end

local function label(text)
    local w = base("sol.UI::TextView*", { text = text })
    function w:setTooltip() end
    created.labels[#created.labels + 1] = w
    return w
end

local function input()
    local f = base("sol.UI::CTextInputField*", { text = "" })
    function f:setText(t, emit)
        if type(emit) ~= "boolean" then error("expected boolean, received no value") end
        self.text = t
    end
    function f:setMaxLength() end
    function f:selectAll() end
    function f:setFocus() end
    function f:onEnter(fn) self.enter = fn end
    function f:onCancel(fn) self.cancel = fn end
    function f:onFocusChange(fn) self.focus = fn end
    created.inputs[#created.inputs + 1] = f
    return f
end

local function component()
    local c = base("sol.UI::CComponent*")
    c.layoutCalls = 0
    function c:setLayout(l)
        c.layoutCalls = c.layoutCalls + 1
        if c.layoutCalls > 1 then error("setLayout called twice") end
        self.layout = l
    end
    return c
end

------------------------------------------------------------
-- FAKE WINDOW AND ENGINE
------------------------------------------------------------

local cells, waits = platformRows({})
local vanilla = vanillaTable(cells)
local pageLayout = layout({ vanilla }, "page")
local page = base("sol.UI::CComponent*", { name = "StationGroupTerminalsComp", layout = pageLayout })
local tabs = base("sol.UI::TabWidget*", { name = "TabWidget" })
local tabPages = { base("sol.UI::CComponent*"), page, base("sol.UI::CComponent*") }
local tabLabels = { "Aperçu", "Terminaux", "Graphiques" }
function tabs:getNumTabs() return 3 end
function tabs:getTab(i) return tabPages[i + 1] end
function tabs:getIndicator(i) return { getText = function() return tabLabels[i + 1] end } end
local window = base("sol.UI::Window*", { name = "Window" })
window.layout = layout({ tabs })
-- The window has a real size, and grows the way ResizeFever resizes these windows.
window.size = { w = 400, h = 600 }
window.setSizeCalls = 0
function window:getContentRect() return { x = 0, y = 0, w = self.size.w, h = self.size.h } end
function window:setSize(s)
    if type(s) ~= "table" or s.w == nil then error("expected api.gui.util.Size") end
    self.size = { w = s.w, h = s.h }
    self.setSizeCalls = self.setSizeCalls + 1
end
-- WHAT WAS MEASURED IN GAME (2026-11-18): a number cell asks for its width (`min=66x27`) and is laid
-- out at 28 px anyway (`rect=... 28x17`); 300 more pixels of window changed nothing.
-- The room of a number cell is the width of column 0 of the CURRENT vanilla table, and nothing else.
cellRoom = function() return col0Width or 28 end

local STATION_GROUP = { stations = { "stationA", "stationB" } }
local STATIONS = { stationA = { terminals = { 1, 2 } }, stationB = { terminals = { 1 } } }
local LINE_STOPS = { ["stationA:0"] = { 901, 902, 901 }, ["stationA:1"] = { 902 }, ["stationB:0"] = {} }
local LINE_NAMES = { [901] = "RER A", [902] = "Transilien J" }
local tableNewRefuses = false

-- WHAT THE GAME DID (2026-12-01): the `_` the GUI state sees answers this mod's keys with the KEY ITSELF
-- (CommonAPI2 binds a global `_` to its own translations) - "PLATFORM_RENAMER_EDITOR_IDLE" on screen.
-- The fake does exactly that, so every French text checked below can only come from the mod's own table.
local underscoreCalls = 0
_G._ = function(key)
    underscoreCalls = underscoreCalls + 1
    return key
end

-- IN GAME `api.util.getLanguage()` ANSWERS AN ENGINE OBJECT, NOT A LUA TABLE (2026-12-03: a French
-- client got the English texts, because `.code` was only read off a table). A coroutine given a
-- metatable is the closest plain-Lua stand-in: `type()` says "thread", and `.code` still answers.
LANG_OBJECT = coroutine.create(function() end)
debug.setmetatable(LANG_OBJECT, { __index = { code = "fr" } })

_G.api = {
    -- The game's language, as `api.util.getLanguage()` answers it (the client plays in French).
    util = { getLanguage = function() return LANG_OBJECT end },
    type = { ComponentType = { STATION_GROUP = "SG", STATION = "ST", NAME = "NAME" } },
    engine = {
        entityExists = function(e) return e == 563050 end,
        getComponent = function(e, kind)
            if kind == "SG" then return e == 563050 and STATION_GROUP or nil end
            if kind == "ST" then return STATIONS[e] end
            if kind == "NAME" then
                if LINE_NAMES[e] then return { name = LINE_NAMES[e] } end
                return { name = "Mantes-la-Jolie" }
            end
        end,
        system = { lineSystem = {
            getLineStopsForTerminal = function(station, terminal)
                return LINE_STOPS[tostring(station) .. ":" .. tostring(terminal)] or {}
            end,
        } },
    },
    gui = {
        comp = {
            TextView = { new = function(t) return label(t) end },
            TextInputField = { new = function() return input() end },
            Component = { new = function(name)
                local c = component()
                c.name = name
                return c
            end },
            --- `Button.new(component, flat)` + `onClick`, the shape Statistics++ / Better Finance use.
            Button = { new = function(content, flat)
                local b = base("sol.UI::Button*", { content = content, flat = flat })
                function b:onClick(fn) self.click = fn end
                created.buttons = created.buttons or {}
                created.buttons[#created.buttons + 1] = b
                return b
            end },
            Table = { new = function(cols)
                if cols == 4 and tableNewRefuses then error("refused") end
                return ourTable(cols)
            end },
        },
        layout = { BoxLayout = { new = function() return layout({}, "box") end } },
        util = {
            getById = function(id) return id == "temp.view.entity_563050" and window or nil end,
            Size = { new = function(w, h) return { w = w, h = h } end },
        },
    },
}
-- `game.interface.getEntity(station).carriers`, as Advanced Statistics reads it. The fixture's two
-- stations are a train station; CARRIERS can turn one into a bus stop for the "trains only" checks.
CARRIERS = { stationA = { RAIL = true }, stationB = { RAIL = true } }
getEntityCalls = 0
_G.game = { interface = {
    sendScriptEvent = function(a, b, c) sent[#sent + 1] = { a, b, c } end,
    getEntity = function(e)
        getEntityCalls = getEntityCalls + 1
        return { carriers = CARRIERS[e] or {} }
    end,
} }

------------------------------------------------------------
-- DRIVE IT
------------------------------------------------------------

package.path = "res/scripts/?.lua;" .. package.path
local ui = require "platform_renamer_ui"

local checks, failed = 0, 0
local function check(what, ok, detail)
    checks = checks + 1
    if not ok then failed = failed + 1 end
    print((ok and "ok   " or "FAIL ") .. what .. (detail ~= nil and ("  [" .. tostring(detail) .. "]") or ""))
end
local function findLine(needle)
    for _, line in ipairs(log) do
        if string.find(line, needle, 1, true) then return line end
    end
end
local function frames(n) for _ = 1, n do ui.guiUpdate() end end
local function editors()
    local out = {}
    for _, item in ipairs(pageLayout.items) do
        if string.find(item.id or "", "PlatformRenamer.editor", 1, true) then out[#out + 1] = item end
    end
    return out
end
local function editorField() return created.inputs[#created.inputs] end
--- The bar is a column: [row: caption, field] then a separator line.
local function editorRow(ed) return ed and ed.layout and ed.layout.items[1] end
local function editorLabel(ed)
    local row = editorRow(ed)
    return row and row.layout and row.layout.items[1]
end
local PICK = "Renommer :"
-- The notice runs on `ui.clock`; the suite drives it by hand, so 0.5 s is exactly 0.5 s here.
local fakeNow = 0
ui.clock = function() return fakeNow end

check("editable numbers are the default", ui.EDIT_NUMBER_CELLS == true)
check("the game answers its language with an object that is NOT a table (as in game)",
    type(api.util.getLanguage()) ~= "table" and api.util.getLanguage().code == "fr")

-- 1. first look on an empty table
ui.guiHandleEvent("temp.view.entity_563050", "idAdded", nil)
frames(30)
check("an empty table: no editor yet", #editors() == 0)

-- 2. the engine fills it: 3 platforms and the pool row
local filled = platformRows({ { n = 1, w = "0/79" }, { n = 2, w = "3/217" }, { n = 3, w = "0/136" },
    { pool = true, w = "0/996" } })
for i, c in ipairs(filled) do cells[i] = c end
frames(90)
local eds = editors()
check("ONE editor, on top of the page", #eds == 1 and pageLayout.items[1] == eds[1]
    and pageLayout.items[2] == vanilla, findLine("editor placed via"))
check("its caption says what to do", editorLabel(eds[1]) ~= nil and editorLabel(eds[1]).text == PICK)
check("the mod read the language off that object: the bar is in French",
    findLine("language 'fr' (getLanguage answered a thread)") ~= nil, findLine("ui: language"))
check("the vanilla table is untouched: visible, same widget, same cells", vanilla.visible == true
    and #pageLayout.items == 2 and #cells == 12 and insertRowCalls == 0)
check("with no name, the game's fixed column 0 is left alone",
    vanilla.layout.items[1].content.colWidth[0] == 28 and vanilla.layout.items[1].content.setColWidthCalls == nil)
check("the waiting counts and the pool row are the game's own, still there",
    cells[5].layout.items[1].text == "3/217" and cells[10].name == "PoolIcon"
    and cells[11].layout.items[1].text == "0/996")
check("with no name yet, the Quais column only follows its bare numbers (no blank 140 px any more)",
    vanilla.layout.items[1].content.colMin ~= nil and vanilla.layout.items[1].content.colMin[0] == 16,
    vanilla.layout.items[1].content.colMin and vanilla.layout.items[1].content.colMin[0])
check("every platform number cell takes a click listener and a tooltip",
    type(cells[1].mouse) == "function" and type(cells[4].mouse) == "function"
    and type(cells[7].mouse) == "function" and cells[1].tooltip ~= nil)
check("the pool row's first cell is left alone", cells[10].mouse == nil)
check("unnamed platforms still read their bare number", cells[1].text == "1" and cells[7].text == "3")

-- 3. the window stays open: idempotent
frames(60 * 10)
check("ten passes later: still one editor, no listener asserted", #editors() == 1
    and findLine("refused a click listener") == nil and findLine("ui error") == nil,
    findLine("ui error"))

-- 4. click on platform 3, type, Enter
cells[7].mouse({ type = 2 })
local field = editorField()
check("a click opens the editor on that platform", editorLabel(eds[1]).text == "Quai 3 :"
    and field.text == "")
field.text = "  Voie C "
field.enter()
ui.guiUpdate()
local edit = sent[#sent]
check("Enter sends the edit with the engine's 0-based pair (3rd platform = station 1, terminal 0)",
    edit ~= nil and edit[1] == "PlatformRenamerEdit" and edit[3].station == 1
    and edit[3].terminal == 0 and edit[3].name == "Voie C")
check("the vanilla number cell now reads the name", cells[7].text == "3 · Voie C", cells[7].text)
-- 2026-11-18 in game: "1Bis" was cut after "1B" - the CELL kept the width of a bare number (10 px).
check("the named cell is given the width of its text (10 characters, \"·\" counted once)",
    cells[7].minSize ~= nil and cells[7].minSize.w == 10 * 8 + 8 and cells[7].minSize.h == 17,
    cells[7].minSize and cells[7].minSize.w)
check("and the column follows the widest cell", vanilla.layout.items[1].content.colMin[0] == 88,
    vanilla.layout.items[1].content.colMin[0])
check("the tooltip carries the full text", string.find(cells[7].tooltip or "", "3 · Voie C", 1, true) ~= nil,
    cells[7].tooltip)
check("and the editor is back to its caption, empty", editorLabel(eds[1]).text == PICK and field.text == "")

-- 5. a cell that already shows a name still reads as its platform, and reopens with the name
local sentBefore = #sent
cells[7].mouse({ type = 2 })
check("re-opening a named platform prefills its name", field.text == "Voie C"
    and editorLabel(eds[1]).text == "Quai 3 :")
field.cancel()
ui.guiUpdate()
check("Escape closes without storing", editorLabel(eds[1]).text == PICK and #sent == sentBefore,
    "sent " .. sentBefore .. " -> " .. #sent)

-- 5b. a very long name is capped, so the window cannot be pushed off screen
cells[4].mouse({ type = 2 })
field.text = string.rep("W", 48)
field.enter()
ui.guiUpdate()
check("a 48-character name is capped at 260 px", cells[4].minSize ~= nil and cells[4].minSize.w == 260
    and vanilla.layout.items[1].content.colMin[0] == 260, cells[4].minSize and cells[4].minSize.w)
check("and its full text is in the tooltip", string.find(cells[4].tooltip or "", string.rep("W", 48), 1, true) ~= nil)
check("the geometry of a named cell is measured once, one pass after the rewrite",
    (function() frames(60); return findLine("geom named cell") ~= nil end)(), findLine("geom named cell"))

-- 5c. THE BAR (trimmed 2026-12-03): caption and field only, no buttons, no line names
local ed1 = editors()[1]
check("the bar is caption + field over a separator line - no buttons any more",
    #editorRow(ed1).layout.items == 2 and created.buttons == nil
    and ed1.layout.items[2] ~= nil and ed1.layout.items[2].name == "HorizontalLine",
    "row items=" .. #editorRow(ed1).layout.items)
check("the field has a fixed width, so the bar does not move while typing",
    field.minSize ~= nil and field.minSize.w == 220, field.minSize and field.minSize.w)
cells[1].mouse({ type = 2 })
check("opening names the platform only - not its lines", editorLabel(ed1).text == "Quai 1 :",
    editorLabel(ed1).text)
local sentNow = #sent
field.cancel()
field.text = "orphan"
field.enter()
ui.guiUpdate()
check("Enter with nothing open stores nothing and clears the field", #sent == sentNow and field.text == "")

-- 5d. "RENOMMAGE DU QUAI {x}..." - only when the rename takes more than 0.5 s
local function publish(rev, n)
    ui.handleEvent("x", "PlatformRenamer/PlatformNames", "PlatformRenamer/PlatformNames",
        { revision = rev, names = { ["563050"] = n } })
end
fakeNow = 10
cells[1].mouse({ type = 2 })
field.text = "Voie A"
field.enter()
ui.guiUpdate()
check("right after Enter the bar is back to its caption", editorLabel(ed1).text == PICK)
fakeNow = 10.3
frames(1)
check("at 0.3 s nothing is shown - no flicker for a fast rename", editorLabel(ed1).text == PICK)
fakeNow = 10.6
frames(1)
check("at 0.6 s without confirmation: 'Renommage du quai 1...'",
    editorLabel(ed1).text == "Renommage du quai 1...", editorLabel(ed1).text)
cells[4].mouse({ type = 2 })
frames(1)
check("a player renaming another platform keeps that caption", editorLabel(ed1).text == "Quai 2 :",
    editorLabel(ed1).text)
field.cancel()
frames(1)
check("and the notice comes back once the bar is free", editorLabel(ed1).text == "Renommage du quai 1...")
fakeNow = 11.2
publish(50, { ["0:0"] = "Voie A" })
frames(1)
check("the engine's names carry the new one: the notice goes", editorLabel(ed1).text == PICK,
    editorLabel(ed1).text)
check("and the log says how long it took", findLine("platform 1 renamed, confirmed after 1.2 s") ~= nil,
    findLine("renamed, confirmed"))

fakeNow = 20
cells[4].mouse({ type = 2 })
field.text = "Voie B"
field.enter()
ui.guiUpdate()
fakeNow = 20.2
publish(51, { ["0:0"] = "Voie A", ["0:1"] = "Voie B" })
frames(1)
fakeNow = 21
frames(1)
check("a rename confirmed within 0.5 s never shows the notice", editorLabel(ed1).text == PICK
    and findLine("platform 2 renamed") == nil)

fakeNow = 30
cells[4].mouse({ type = 2 })
field.text = "Voie T"
field.enter()
ui.guiUpdate()
fakeNow = 30.6
frames(1)
check("an unconfirmed rename shows the notice", editorLabel(ed1).text == "Renommage du quai 2...")
fakeNow = 46
frames(1)
check("but never forever: after 15 s it goes, and one line says so", editorLabel(ed1).text == PICK
    and findLine("no confirmation after 15 s") ~= nil, findLine("no confirmation"))

-- 6. a published name reaches the vanilla cells
ui.handleEvent("x", "PlatformRenamer/PlatformNames", "PlatformRenamer/PlatformNames",
    { revision = 9, names = { ["563050"] = { ["0:0"] = "Voie A", ["1:0"] = "Voie C" } } })
ui.guiUpdate()
check("a published name is written into its number cell", cells[1].text == "1 · Voie A", cells[1].text)

-- 7. clearing: an empty field removes the name
cells[1].mouse({ type = 2 })
field.text = ""
field.enter()
ui.guiUpdate()
check("an emptied field clears the name and the cell reads its bare number again",
    sent[#sent][3].name == nil and cells[1].text == "1", cells[1].text)

-- 8. the engine rebuilds its table (a module added): new widgets, hooked again, names applied
STATIONS.stationB = { terminals = { 1, 2 } }
local rebuilt = platformRows({ { n = 1, w = "0/79" }, { n = 2, w = "0/217" }, { n = 3, w = "0/136" },
    { n = 4, w = "0/50" }, { pool = true, w = "0/996" } })
local vanilla2 = vanillaTable(rebuilt)
pageLayout.items[2] = vanilla2
frames(60)
check("the rebuilt table's cells are hooked and named", type(rebuilt[10].mouse) == "function"
    and rebuilt[7].text == "3 · Voie C" and rebuilt[10].text == "4", rebuilt[7].text)
check("and still one editor", #editors() == 1)

-- 8b. THE COLUMN, NOT THE WINDOW (in game: the window grew 400 -> 700 by 21 px steps, the cell 0 px)
check("the window is never resized any more", window.setSizeCalls == 0 and window.size.w == 400,
    window.size.w .. " after " .. window.setSizeCalls .. " call(s)")
local content2 = vanilla2.layout.items[1].content
check("column 0 of the rebuilt table is given its FIXED width: the widest text",
    content2.colWidth[0] == 88, content2.colWidth[0])  -- "3 · Voie C", the only name left by then
check("so the named cells now get their room", rebuilt[7]:getContentRect().w == rebuilt[7].minSize.w,
    rebuilt[7]:getContentRect().w .. " of " .. rebuilt[7].minSize.w)
local setCalls = content2.setColWidthCalls
frames(60 * 5)
check("asked once per width, not on every pass", content2.setColWidthCalls == setCalls,
    tostring(setCalls) .. " -> " .. tostring(content2.setColWidthCalls))
check("and the column widths are logged before and after", findLine("columns before: c0=28") ~= nil
    and findLine("columns after: c0=") ~= nil, findLine("columns after"))

-- 9. the window is reopened on the same id
ui.guiHandleEvent("temp.view.entity_563050", "idAdded", nil)
frames(200)
check("a reopened window gets no second editor", #editors() == 1, "editors=" .. #editors())

-- 10. THE RELOAD (in game 2026-11-18: the names survived, the window showed bare numbers again).
--     The names reach the GUI state through `save` (engine copy) -> `load` (GUI copy), never through
--     `handleEvent`, which runs in the engine state only.
local saved = ui.save()
check("the UI script's save carries the names it adopted (plain tables)",
    type(saved) == "table" and type(saved.names) == "table" and saved.names["563050"] ~= nil
    and saved.names["563050"]["1:0"] == "Voie C")
package.loaded["platform_renamer_ui"] = nil
local gui = require "platform_renamer_ui"      -- a fresh GUI state: holds no name at all
gui.guiHandleEvent("temp.view.entity_563050", "idAdded", nil)
for _ = 1, 130 do gui.guiUpdate() end
local fresh = platformRows({ { n = 1, w = "0/79" }, { n = 2, w = "0/217" }, { n = 3, w = "0/136" },
    { n = 4, w = "0/50" }, { pool = true, w = "0/996" } })
pageLayout.items[2] = vanillaTable(fresh)      -- the reloaded game builds a new vanilla table
for _ = 1, 61 do gui.guiUpdate() end
check("a reloaded table starts on bare numbers", fresh[7].text == "3")
gui.load(saved)                                -- what the engine copy's save hands the GUI copy
for _ = 1, 2 do gui.guiUpdate() end
check("after `load`, the reloaded window shows the names again", fresh[7].text == "3 · Voie C",
    fresh[7].text)
check("and says where they came from", findLine("via load (GUI state)") ~= nil, findLine("via load"))
local before = #log
for _ = 1, 1000 do gui.load(saved) end
check("a thousand identical loads cost nothing - no log, no rewrite", #log == before, #log - before)

-- 11. TRAINS AND SHIPS ONLY (2026-12-03): a bus station's Terminaux tab is left exactly as the game has it.
check("the train station was recognised as one, once", findLine("(RAIL, RAIL) -> train/ship station, editable") ~= nil,
    findLine("-> train/ship station"))
package.loaded["platform_renamer_ui"] = nil
local bus = require "platform_renamer_ui"
CARRIERS = { stationA = { ROAD = true }, stationB = { ROAD = true } }
local busCells = platformRows({ { n = 1, w = "0/40" }, { n = 2, w = "0/40" } })
local busTable = vanillaTable(busCells)
pageLayout.items = { busTable }
bus.guiHandleEvent("temp.view.entity_563050", "idAdded", nil)
for _ = 1, 400 do bus.guiUpdate() end
check("a bus station gets no editor", #editors() == 0, "editors=" .. #editors())
check("and its numbers are not touched: no click, no text, no width",
    busCells[1].mouse == nil and busCells[1].text == "1" and busCells[1].minSize == nil
    and busTable.layout.items[1].content.colMin == nil)
check("the log says why, once", findLine("(ROAD, ROAD) -> not a train or ship station, left alone") ~= nil,
    findLine("not a train or ship station"))
local callsBefore = getEntityCalls
for _ = 1, 400 do bus.guiUpdate() end
check("the answer is cached: the stations are not asked again", getEntityCalls == callsBefore,
    callsBefore .. " -> " .. getEntityCalls)

package.loaded["platform_renamer_ui"] = nil
local port = require "platform_renamer_ui"
CARRIERS = { stationA = { WATER = true }, stationB = {} }
local portCells = platformRows({ { n = 1, w = "0/40" } })
pageLayout.items = { vanillaTable(portCells) }
port.guiHandleEvent("temp.view.entity_563050", "idAdded", nil)
for _ = 1, 130 do port.guiUpdate() end
check("a ship station is editable", #editors() == 1 and type(portCells[1].mouse) == "function")

-- THE LINE MANAGER (2026-12-07): the platform picker of each stop shows the name, when there is one.
-- Shape read in game by probe v3: Table > ScrollArea > content, 8 cells per stop; cell 0 the stop
-- number, cell 1 the station name, cell 3 a ComboBox whose button holds the flat number's TextView.
package.loaded["platform_renamer_ui"] = nil
local lines = require "platform_renamer_ui"
CARRIERS = { stationA = { RAIL = true }, stationB = { RAIL = true } }
local function picker(index)
    local digit = textView(tostring(index + 1))
    local button = base("sol.UI::Button*", {})
    button.layout = layout({ base("sol.UI::ImageView*", {}), digit })
    -- A part beside the button holding TextViews of its own (a hypothetical list): the label must
    -- still be read under the Button only.
    local items = { textView("1"), textView("2"), textView("3") }
    local list = base("sol.UI::CComponent*", { visible = false })
    list.layout = layout(items)
    local combo = base("sol.UI::ComboBox*", { index = index })
    combo.layout = layout({ list, button })
    function combo:getCurrentIndex() return self.index end
    function combo:getNumItems() return 3 end
    lmLists = lmLists or {}
    lmLists[#lmLists + 1] = items
    return combo, digit
end
local function wrapped(child)
    local c = base("sol.UI::CComponent*", {})
    c.layout = layout({ child })
    return c
end
local lmCells, lmDigits = {}, {}
local function stop(n, station, index)
    local combo, digit = picker(index)
    lmDigits[#lmDigits + 1] = digit
    lmCells[#lmCells + 1] = wrapped(textView(tostring(n)))
    lmCells[#lmCells + 1] = wrapped(textView(station))
    lmCells[#lmCells + 1] = base("sol.UI::CComponent*", {})
    lmCells[#lmCells + 1] = wrapped(combo)
    for _ = 1, 4 do lmCells[#lmCells + 1] = base("sol.UI::CComponent*", {}) end
end
stop(1, "Mantes-la-Jolie", 1)   -- flat 2 = station 0, terminal 1: named "Voie B"
stop(2, "Paris", 0)             -- a group with no name at all: untouched
stop(3, "Mantes-la-Jolie", 2)   -- flat 3 = station 1, terminal 0: named "Voie Z"
stop(4, "Mantes-la-Jolie", 0)   -- flat 1 = station 0, terminal 0: no name, keeps "1"
local stopsContent = base("sol.UI::CComponent*", {})
stopsContent.layout = layout(lmCells)
local stopsScroll = base("sol.UI::ScrollArea*", { content = stopsContent })
local stopsTable = base("sol.UI::Table*", {})
stopsTable.layout = layout({ stopsScroll })
local linesList = base("sol.UI::Table*", {})          -- the left list of lines: no picker, not it
linesList.layout = layout({ textView("ICE") })
local lineWindow = base("sol.UI::Window*", {})
lineWindow.layout = layout({ linesList, stopsTable })
local hiddenWindow = base("sol.UI::Window*", { visible = false })
local mainView = base("sol.UI::CRendererComponent*", { id = "mainView" })
mainView.layout = layout({ hiddenWindow, lineWindow })
local lmButton = base("sol.UI::ToggleButton*", { id = "menu.lineManager", selected = false })
function lmButton:isSelected() return self.selected end
local savedGetById = api.gui.util.getById
api.gui.util.getById = function(id)
    if id == "mainView" then return mainView end
    if id == "menu.lineManager" then return lmButton end
    return savedGetById(id)
end
lines.load({ revision = 7, names = { ["563050"] = { ["0:1"] = "Voie B", ["1:0"] = "Voie Z" } } })

for _ = 1, 40 do lines.guiUpdate() end
check("line manager closed: nothing touched", lmDigits[1].text == "2" and lmDigits[3].text == "3")
lmButton.selected = true
for _ = 1, 40 do lines.guiUpdate() end
check("open: the named platform shows its name only", lmDigits[1].text == "Voie B", lmDigits[1].text)
check("open: a platform of another station of the group too", lmDigits[3].text == "Voie Z", lmDigits[3].text)
check("a station with no name keeps the number", lmDigits[2].text == "1", lmDigits[2].text)
check("an unnamed platform of a named station keeps the number", lmDigits[4].text == "1", lmDigits[4].text)
check("the log says where the table was found", findLine("lines: stops table found") ~= nil)
-- The engine writes the digit back when the player picks another platform: the next pass follows.
lmCells[4].layout.items[1].index = 2
lmDigits[1].text = "3"
for _ = 1, 20 do lines.guiUpdate() end
check("another platform picked: its name follows", lmDigits[1].text == "Voie Z", lmDigits[1].text)
-- A renamed platform reaches the picker without reopening the window.
lines.load({ revision = 8, names = { ["563050"] = { ["0:1"] = "Voie B", ["1:0"] = "Quai Z" } } })
for _ = 1, 20 do lines.guiUpdate() end
check("a new name reaches the open picker", lmDigits[1].text == "Quai Z" and lmDigits[3].text == "Quai Z")
-- A name removed: back to the number.
lines.load({ revision = 9, names = { ["563050"] = { ["0:1"] = "Voie B" } } })
for _ = 1, 20 do lines.guiUpdate() end
check("a cleared name gives the number back", lmDigits[3].text == "3", lmDigits[3].text)
-- The open list is drawn by the engine from the items (no item text setter),
-- so it is never touched; and a TextView beside the button is never mistaken for the button's.
check("the label is the button's, never a TextView beside it", lmLists[1][1].text == "1"
    and lmLists[1][2].text == "2" and lmLists[1][3].text == "3"
    and (lmDigits[1].text == "Quai Z" or lmDigits[1].text == "3"), lmDigits[1].text)
api.gui.util.getById = savedGetById

-- EVERY GAME LANGUAGE (2026-12-07): the tab is found by its caption in the client's language, and the
-- editor speaks that language. The captions are the game's own translation of "Terminals" (read out
-- of res/strings/<lang>/LC_MESSAGES of the install); the code is what `getLanguage().code` may answer.
local LANGUAGE_CASES = {
    { code = "en",    tab = "Terminals",  idle = "Rename:",         open = "Platform 1:" },
    { code = "de",    tab = "Terminals",  idle = "Umbenennen:",     open = "Gleis 1:" },
    { code = "es",    tab = "Terminales", idle = "Renombrar:",      open = "Andén 1:" },
    { code = "it",    tab = "Terminal",   idle = "Rinomina:",       open = "Binario 1:" },
    { code = "nl",    tab = "Terminals",  idle = "Hernoemen:",      open = "Perron 1:" },
    { code = "pl",    tab = "Terminale",  idle = "Zmień nazwę:",    open = "Peron 1:" },
    { code = "pt_BR", tab = "Terminais",  idle = "Renomear:",       open = "Plataforma 1:" },
    { code = "pt",    tab = "Terminais",  idle = "Renomear:",       open = "Plataforma 1:" },
    { code = "ru",    tab = "Терминалы",  idle = "Переименовать:",  open = "Платформа 1:" },
    { code = "ja",    tab = "ターミナル", idle = "名前を変更:",     open = "1番線:" },
    { code = "ko",    tab = "터미널",     idle = "이름 변경:",      open = "1번 승강장:" },
    { code = "zh_CN", tab = "航站楼",     idle = "重命名：",        open = "1号站台：" },
    { code = "zh-TW", tab = "航廈",       idle = "重新命名：",      open = "第1月臺：" },
    { code = "zh",    tab = "航站楼",     idle = "重命名：",        open = "1号站台：" },
}
local savedLang, savedTab = LANG_OBJECT, tabLabels[2]
CARRIERS = { stationA = { RAIL = true }, stationB = { RAIL = true } }
for _, case in ipairs(LANGUAGE_CASES) do
    LANG_OBJECT = { code = case.code }
    tabLabels[2] = case.tab
    package.loaded["platform_renamer_ui"] = nil
    local m = require "platform_renamer_ui"
    local cells = platformRows({ { n = 1, w = "0/40" } })
    pageLayout.items = { vanillaTable(cells) }
    m.guiHandleEvent("temp.view.entity_563050", "idAdded", nil)
    for _ = 1, 130 do m.guiUpdate() end
    local eds = editors()
    local label = eds[1] and editorLabel(eds[1])
    local idleOk = label ~= nil and label.text == case.idle
    if type(cells[1].mouse) == "function" then cells[1].mouse({ type = 2 }) end
    for _ = 1, 2 do m.guiUpdate() end
    check(case.code .. ": tab '" .. case.tab .. "' found, editor in that language",
        #eds == 1 and idleOk and label.text == case.open,
        tostring(#eds) .. " editor(s), caption '" .. tostring(label and label.text) .. "'")
end
LANG_OBJECT, tabLabels[2] = savedLang, savedTab
package.loaded["platform_renamer_ui"] = nil

check("no ui error at any point", findLine("ui error") == nil, findLine("ui error"))
check("no fallback was needed", findLine("falling back") == nil, findLine("falling back"))

print(("\n%d checks, %d failed"):format(checks, failed))
if failed > 0 then os.exit(1) end
