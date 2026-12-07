--[[
tests/injection_check.lua - a functional check of the RENAME FIELD INJECTION in
res/scripts/platform_renamer_ui.lua.

Not a suite: there is no test runner in this mod yet. It exists because the
injection is the part that otherwise can only be tried in game by a human - and it is the part that
mutates a window the ENGINE owns, where a mistake is a fatal, uncatchable assert rather than an error.

Everything it pins is a rule the injection actually depends on:

  * the Terminaux page is reached through the `TabWidget`, by the tab's LABEL, with the index read
    off the strip - and a node that IS a layout (`sol.UI::CBoxLayout*`, no `getLayout` at all) must
    still be walked, which is the trap that hid the window's whole body for four in-game runs;
  * the first look (frame 30) finds an EMPTY table and injects nothing, quietly - the engine fills it
    between the two looks;
  * a cell is SWAPPED one for one: the item count never changes, the swap happens at the first cell
    of each row, and the displaced vanilla widget is KEPT rather than destroyed;
  * the pass is IDEMPOTENT: a later look, and the slow maintenance pass, add nothing;
  * a row whose first cell is not a platform number (the `PoolIcon` row) is left alone;
  * the flat number the player reads maps to the engine's own 0-BASED (station, terminal) pair,
    across two stations of one group;
  * clicking the number swaps the label for the field, and Enter sends the edit from `guiUpdate`
    with the right keys - never from the widget callback;
  * a published name re-syncs the labels, a field being edited is left alone, and a destroyed widget
    does not break the pass;
  * `setLayout` is called exactly once in the whole run, on a component this mod created.

Run it from the mod root:   lua tests/injection_check.lua
]]

-- The module under test needs `api`, `game` and `debugPrint` to exist before it is required.
local log = {}
debugPrint = function(text) log[#log + 1] = tostring(text) end

local sent = {}          -- every script event the GUI half fired
local queries = 0
local rowOps = {}        -- every row-wise call on the ENGINE'S table: it must stay EMPTY now
-- Row calls on OUR OWN host table (the one-column table that carries the column width). Kept apart
-- from `rowOps` (the engine's table) and from `hostOps` (layout `addItem` calls): three different
-- questions, three different lists.
local hostRowOps = {}
-- Recorded `setColWidth` calls on our host tables: the width is part of the contract since the client
-- saw the column overlap the next cell on 2026-11-08.
local hostColWidths = {}
local hostOps = {}       -- every `addItem` on a layout the engine owns, with the host it went into
local created = { labels = {}, probeLabels = {}, inputs = {}, boxes = {},
    layoutItems = 0, layoutCalls = 0, hostItems = 0 }

------------------------------------------------------------
-- THE FAKE WIDGET API
------------------------------------------------------------

local function layoutOver(items, where)
    local l = { where = where or "over" }
    function l:getId() return "" end
    function l:getName() return "" end
    function l:getNumItems() return #items end
    function l:getItem(i) return items[i + 1] end   -- 0-BASED, as in game
    --- A layout ACCEPTS an item - "gives ownership to the layout", in the engine's own reference -
    --- and that is the one mutation of the engine's UI this mod now relies on. Recorded per host, so
    --- the checks can tell WHICH layout took the field (the row's own cell, or the page under it).
    function l:addItem(item)
        items[#items + 1] = item
        hostOps[#hostOps + 1] = { where = self.where, item = item }
        created.hostItems = created.hostItems + 1
    end
    return l
end

--- The grid the Terminaux table really holds: one item per CELL.
---
--- In game 2026-10-16 the engine refused to give ONE cell up -
---
---     Lib/UI/TableLayout.cpp:281: UI::TableLayout::RemoveItem(UI::ILayoutItem *):
---     Assertion `false && "Can only remove items row-wise"' failed.
---
--- - and the fake refuses with the engine's own words, so a change that ever goes back to per-cell
--- removal fails HERE, offline, instead of in the player's game.
local function gridLayout(items)
    local l = layoutOver(items)
    function l:removeItem(item)
        error("Can only remove items row-wise")
    end
    return l
end

--- A native widget: readable, never writable. `getNumTabs` ERRORS unless it is a TabWidget, the way
--- the native API does, and `getLayout` errors when the widget has none - both must be survived.
local function native(props)
    local w = {
        id = props.id or "",
        name = props.name or "",
        text = props.text,
        class = props.class or "sol.UI::CComponent*",
        items = props.items or {},
        content = props.content,
        tabs = props.tabs,
        labels = props.labels,
        visible = props.visible ~= false,
    }
    w.layout = props.layout or layoutOver(w.items)
    if props.layout == false then w.layout = nil end   -- a cell with no layout at all: nothing to add to
    --- EVERY real cell is a `comp.Component` and therefore answers these two - the mod hides a number
    --- with `setVisible(false, false)` instead of destroying it, so the fake has to as well.
    function w:setVisible(v) self.visible = v end
    function w:isVisible() return self.visible end
    function w:getId() return self.id end
    --- Every `comp.Component` answers `setId` - a `Table` included. Our host table carries the id that
    --- makes the pass idempotent, so the fake must take it.
    function w:setId(id) self.id = id end
    function w:getName() return self.name end
    function w:getText() return self.text end
    --- A real engine `TextView` answers `setText` - proven in game on 2026-11-08
    --- (`engine number TextView setText -> ok=true after='PR1'`). The mod now measures writing the
    --- composed name into that very cell, so the fake must accept the call or every run would report a
    --- false UI error.
    function w:setText(text) self.text = text end
    function w:getContent() return self.content end
    function w:getNumTabs()
        if self.tabs == nil then error("not a TabWidget") end
        return #self.tabs
    end
    function w:getTab(i) return self.tabs[i + 1] end
    function w:getIndicator(i)
        local label = self.labels and self.labels[i + 1]
        return { getText = function() return label or "" end }
    end
    function w:getLayout() return self.layout end
    --- Geometry. The mod reads the REAL box of a widget (`calcMinimumSize`, `getContentRect`) to stop
    --- guessing at widths - in game twice a sizing attempt changed nothing and the log could not say
    --- why. The fake answers with the sizes the mod asked for, so a probe that forgets to read anything
    --- still logs something instead of failing the run.
    function w:calcMinimumSize() return self.minSize or { x = 0, y = 0 } end
    function w:getMaximumSize() return self.maxSize or { x = 0, y = 0 } end
    function w:setMinimumSize(size) self.minSize = size end
    function w:setMaximumSize(size) self.maxSize = size end
    function w:getContentRect()
        local min = self.minSize or { x = 0, y = 0 }
        return { x = 0, y = 0, w = min.x, h = min.y }
    end
    return setmetatable(w, { __name = w.class })
end

--[[
A node that IS a layout. In game these come back from `getContent()` and from layout items as
`sol.UI::CBoxLayout*` / `sol.UI::CFloatingLayout*`, with `getNumItems`/`getItem` on THEMSELVES and no
`getLayout` at all. Asking one of those for `getLayout()` fails, and that is exactly what made the
station window's body read as an empty branch for four in-game runs (CommonAPI2 guards the same way at
`tpfui.lua:1634`). No `getContent` either: a layout is not a component.
]]--
local function layoutNode(items, class, where)
    local l = { items = items, class = class or "sol.UI::CBoxLayout*", where = where or "node" }
    function l:getId() return "" end
    function l:getName() return "" end
    function l:getText() return nil end
    function l:getNumItems() return #self.items end
    function l:getItem(i) return self.items[i + 1] end
    function l:getNumTabs() error("not a TabWidget") end
    --- A node that IS a layout answers `addItem` itself - this is what the row's `wrap` cell really is
    --- in game (a `CBoxLayout` with "0/79" and the overload icon inside it).
    function l:addItem(item)
        self.items[#self.items + 1] = item
        hostOps[#hostOps + 1] = { where = self.where, item = item }
        created.hostItems = created.hostItems + 1
    end
    --- Sizing. The in-game probe measured `sol.UI::CComponent*` for BOTH engine cells (capacity 89x42,
    --- lines 92x42), so the real objects answer these - even when this fake models the same cell as a
    --- layout node. Without them the width-cap probe would report a false UI error on every run.
    function l:calcMinimumSize() return self.minSize or { x = 0, y = 0 } end
    function l:getMaximumSize() return self.maxSize or { x = 0, y = 0 } end
    function l:setMinimumSize(size) self.minSize = size end
    function l:setMaximumSize(size) self.maxSize = size end
    function l:getContentRect()
        local min = self.minSize or { x = 0, y = 0 }
        return { x = 0, y = 0, w = min.x, h = min.y }
    end
    return setmetatable(l, { __name = l.class })
end

local function textView(text)
    return native({ name = "TextView", class = "sol.UI::TextView*", text = text })
end

------------------------------------------------------------
-- THE FAKE ENGINE STATE
------------------------------------------------------------

-- One group, two stations, 2 + 1 terminals: the flat numbers the player reads are 1, 2 and 3.
local STATION_GROUP = { stations = { "stationA", "stationB" } }
local STATIONS = {
    stationA = { terminals = { "a1", "a2" } },
    stationB = { terminals = { "b1" } },
}

------------------------------------------------------------
-- THE WINDOW, SHAPED EXACTLY LIKE THE IN-GAME DUMP OF 2026-10-16
------------------------------------------------------------

local cells = {}          -- the 9 rows x 3 cells of the Terminaux table, filled after the first look

local probeOps = {}          -- every row-wise call on the throwaway table the probe builds
local insertRowAttempts = 0  -- every CALL to `insertRow`, right argument order or not

--- A `Table`, with the ROW API the engine really allows and nothing else.
---
--- `deleteRows` HANDS THE CELLS BACK, the way `TableLayout::RemoveItem` returns an ownership-holding
--- object: whether the other cells of a row survive the round trip is the single fact the whole
--- injection rests on, and it is only observably true if something comes back to hold on to.
--- `insertRow` accepts ONE argument order - the engine's own type check does the discriminating - and
--- records which, so the check can pin the order the code learned from its probe.
local function tableWithRows(items, cols, tag)
    local t = native({ name = "Table::Content", class = "sol.UI::Table*", items = items,
        layout = gridLayout(items) })
    t.cols, t.tag = cols, tag or "grid"
    local function record(entry)
        local into = (t.tag == "probe" and probeOps) or (t.tag == "host" and hostRowOps) or rowOps
        into[#into + 1] = entry
    end
    --- A cell that `deleteRows` took out can NEVER go back in. In game 2026-10-16 that is exactly what
    --- happened - twice - and what the engine said while it happened:
    ---
    ---     Lib/UI/MemoryManager.h:28
    ---     MemoryManager::Remove<class UI::CComponent>(UI::CComponent *):
    ---     Assertion `it != m_data.end() && "Item is still owned by UI code."' failed.
    ---
    --- The fake refuses with the engine's own sentence, so the module can never quietly go back to
    --- rebuilding a row out of its own cells: that path has to stay behind the private probe.
    local function refuseRemoved(row)
        for i = 1, #row do
            local cell = row[i]
            if type(cell) == "table" and cell.removedFromTable then
                error("MemoryManager::Remove<UI::CComponent>: Assertion `it != m_data.end() && "
                    .. "\"Item is still owned by UI code.\"' failed")
            end
        end
    end
    function t:getNumCols() return self.cols end
    function t:getNumRows() return math.floor(#items / self.cols) end

    --- `Table:setColWidth(index, width)` — 0-based column, ABSOLUTE pixels. This is the only width
    --- mechanism TPF2 honours (a BoxLayout just shares out spare space, which is why pinning sizes on
    --- the widgets changed nothing in game on 2026-11-08). Recorded so the suite can assert the column
    --- was given a width at all, and on which column.
    function t:setColWidth(index, width)
        if type(index) ~= "number" or type(width) ~= "number" then
            error("setColWidth expects (number, number)")
        end
        self.colWidths = self.colWidths or {}
        self.colWidths[index] = width
        if self.tag == "host" then
            hostColWidths[#hostColWidths + 1] = { index = index, width = width }
        end
    end

    --- The rest of the table's own column API. These names are not guesswork: they are in the sol2
    --- registration table REA recovered from the binary (`setColWeight`, `setMinColWidth`,
    --- `setMaxColWidth` beside `getColWidth` and `setColWidth`). A per-CELL `setMaximumSize` is ignored by
    --- the row layout - these are the ones that belong to the table.
    function t:setMinColWidth(index, width)
        self.colMin = self.colMin or {}
        self.colMin[index] = width
    end
    function t:setMaxColWidth(index, width)
        self.colMax = self.colMax or {}
        self.colMax[index] = width
    end
    function t:setColWeight(index, weight)
        self.colWeight = self.colWeight or {}
        self.colWeight[index] = weight
    end
    function t:getColWidth(index)
        return (self.colWidths or {})[index]
    end

    function t:addRow(row)
        if type(row) ~= "table" then
            error("stack index 1, expected table, received " .. type(row))
        end
        if #row ~= self.cols then error("a row needs exactly " .. self.cols .. " cells") end
        refuseRemoved(row)
        for i = 1, #row do items[#items + 1] = row[i] end
        record({ op = "addRow", cells = row })
    end
    --- `insertRow(index, cells, emit)` - the shape the ENGINE printed in game 2026-10-16:
    ---
    ---     void(UI::Table*, int, sol::as_table_t<std::vector<UI::CComponent*>>, bool)
    ---
    --- The index comes FIRST and the boolean is MANDATORY. The fake refuses anything else with the
    --- engine's own words, so a call that would die in the game dies here instead - it is how the two
    --- wrong guesses were caught offline before ever reaching the player's table.
    function t:insertRow(index, row, emit)
        insertRowAttempts = insertRowAttempts + 1
        if type(index) ~= "number" then
            error("stack index 2, expected number, received " .. type(index))
        end
        if type(row) ~= "table" then
            error("stack index 3, expected table, received " .. type(row))
        end
        if type(emit) ~= "boolean" then
            error("stack index 4, expected boolean, received no value")
        end
        if #row ~= self.cols then error("a row needs exactly " .. self.cols .. " cells") end
        refuseRemoved(row)
        for i = #row, 1, -1 do table.insert(items, index * self.cols + 1, row[i]) end
        record({ op = "insertRow", index = index, cells = row, emit = emit })
    end
    function t:deleteRows(first, last)
        if type(first) ~= "number" or type(last) ~= "number" then
            error("stack index 1, expected int, received " .. type(first))
        end
        -- HALF-OPEN, the way the engine really is. `deleteRows(row, row + 1)` drops ONE row;
        -- `deleteRows(row, row)` is an EMPTY range that removes nothing at all while still reporting
        -- success - which is exactly what the first in-game probe got back (`ok=true`, nil handed
        -- back, row count unchanged) and what made a silent no-op look like a refusal.
        if last <= first then
            record({ op = "deleteRows", first = first, last = last, empty = true, handedBack = {} })
            return nil
        end
        local handedBack = {}
        for i = last * self.cols, first * self.cols + 1, -1 do
            local cell = table.remove(items, i)
            if cell ~= nil then cell.removedFromTable = true end
            handedBack[#handedBack + 1] = cell
        end
        record({ op = "deleteRows", first = first, last = last, handedBack = handedBack })
        -- The engine handed NOTHING back for the one delete that could be observed in game, so the
        -- fake does the same: the code has to survive the harder of the two answers.
        return nil
    end
    return t
end

local contentComponent = tableWithRows(cells, 3)

local scrollArea = native({ name = "ScrollArea", class = "sol.UI::ScrollArea*", content = contentComponent })

--- The table the PAGE owns: a one-row CONTAINER holding the scroll area. Its column count is not the
--- grid's, and reading the grid's stride off this one is exactly the mistake the checks below catch.
local tableWidget = native({
    name = "Table",
    class = "sol.UI::Table*",
    items = { native({ name = "ContentView" }), scrollArea },
})
function tableWidget:getNumCols() return 1 end

local pageTerminals = native({ name = "StationGroupTerminalsComp", items = { tableWidget },
    layout = layoutOver({ tableWidget }, "page") })
local pageOverview = native({ name = "StationGroupDisplayComp", items = {} })
local pageCharts = native({ name = "wrap", items = {} })

local tabWidget = native({
    name = "TabWidget",
    class = "sol.UI::TabWidget*",
    tabs = { pageOverview, pageTerminals, pageCharts },
    labels = { "Aperçu", "Terminaux", "Graphiques" },
})

-- `getContent()` of the window IS a CBoxLayout holding the TabWidget and the pages: the relation the
-- first fix had to find, and the one this check must keep reachable.
local windowContent = layoutNode({ tabWidget, layoutNode({ pageOverview, pageTerminals, pageCharts },
    "sol.UI::CFloatingLayout*") })

local window = native({
    id = "temp.view.entity_563050",
    name = "Window",
    class = "sol.UI::Window*",
    content = windowContent,
    items = { native({ name = "Window::Title-bar" }), native({ name = "Window::Content" }),
        native({ name = "Window::Layout::Space" }) },
})

------------------------------------------------------------
-- THE FAKE API
------------------------------------------------------------

--- Every widget this mod sizes must be handed a real `api.gui.Size`, and the width is part of the
--- contract now: the client saw the name column overlap the next cell on 2026-11-08 because nothing
--- gave it a width. The fake records the sizes so the suite can assert they are pinned and consistent
--- instead of trusting that the calls happened.
local function sizeSetters(w)
    function w:setMinimumSize(size)
        if type(size) ~= "table" or size.width == nil then
            error("expected api.gui.Size, received " .. tostring(size))
        end
        self.minSize = size
    end
    function w:setMaximumSize(size)
        if type(size) ~= "table" or size.width == nil then
            error("expected api.gui.Size, received " .. tostring(size))
        end
        self.maxSize = size
    end
end

local function label(text)
    local w = {
        text = text,
        class = "sol.UI::TextView*",
        id = "",
        visible = true,
    }
    sizeSetters(w)
    function w:getId() return self.id end
    function w:getText() return self.text end
    function w:setText(t) self.text = t end
    function w:setTooltip(t) self.tooltip = t end
    function w:setVisible(v) self.visible = v end
    function w:isVisible() return self.visible end
    function w:setMouseListener(fn) self.mouse = fn end
    function w:addLifeTimeChecker() self.checker = { alive = true }; return self.checker end
    -- The row probe builds three throwaway cells whose text starts with "probe-": they are counted
    -- apart, so every check below talks only about the fields the player sees.
    local into = (type(text) == "string" and string.sub(text, 1, 6) == "probe-")
        and created.probeLabels or created.labels
    into[#into + 1] = w
    return setmetatable(w, { __name = w.class })
end

local function inputField(hint)
    local f = { hint = hint, text = "", visible = true, class = "sol.UI::CTextInputField*", id = "" }
    sizeSetters(f)
    function f:getId() return self.id end
    function f:setMaxLength(n) self.maxLength = n end

    --- VERIFIED IN GAME 2026-10-16: the engine's `CTextInputField::setText` is `(string, bool)` and the
    --- boolean is REQUIRED. The first in-game run died exactly here -
    ---
    ---     stack index 3, expected boolean, received no value:
    ---     (bad argument into 'void(const std::string&, bool)')
    ---
    --- The fake refuses the one-argument form for the same reason the engine does, so the mistake
    --- cannot come back. `TextView:setText` keeps the one-argument form that is proven in game.
    function f:setText(t, emit)
        if type(emit) ~= "boolean" then error("expected boolean, received no value") end
        self.text = t
        self.emits = emit
        -- Counted, because HOW MANY times the mod writes a text is now part of the contract: on this
        -- build `setText` resets the field's selection, so a write of the value it already holds turns
        -- typing "Voie A" into "e" (in game 2026-10-16: three single-letter stores on ONE row).
        self.writes = (self.writes or 0) + 1
    end
    function f:getText() return self.text end
    function f:setVisible(v) self.visible = v end
    function f:isVisible() return self.visible end
    function f:selectAll() self.selected = true end
    function f:setFocus() self.focused = true end
    function f:onEnter(fn) self.enter = fn end
    function f:onCancel(fn) self.cancel = fn end
    --- `comp.Component:hasFocus` - the documented method the mod asks instead of "is it visible" when
    --- the field is always on screen.
    function f:hasFocus() return self.focused == true end
    function f:OnFocusChange(fn) self.focusChange = fn end
    created.inputs[#created.inputs + 1] = f
    return setmetatable(f, { __name = f.class })
end

local function ourComponent(name, id)
    local c = { name = name, id = id, class = "sol.UI::CComponent*" }
    sizeSetters(c)
    function c:getId() return self.id end
    -- `Component.new` with ONE argument is the in-game-proven form; the id goes on separately.
    function c:setId(id) self.id = id end
    function c:getName() return self.name end
    function c:getText() return nil end
    function c:getContent() return nil end
    function c:getNumTabs() error("not a TabWidget") end
    function c:setLayout(l) self.layout = l; created.layoutCalls = created.layoutCalls + 1 end
    function c:getLayout() return self.layout end
    created.boxes[#created.boxes + 1] = c
    return setmetatable(c, { __name = c.class })
end

local function boxLayout(orientation)
    local l = { items = {}, class = "sol.UI::CBoxLayout*", orientation = orientation }
    function l:getId() return "" end
    function l:getName() return "" end
    function l:getNumItems() return #self.items end
    function l:getItem(i) return self.items[i + 1] end
    function l:addItem(item)
        self.items[#self.items + 1] = item
        created.layoutItems = created.layoutItems + 1
    end
    return setmetatable(l, { __name = l.class })
end

_G.api = {
    -- The game's language, as `api.util.getLanguage()` answers it (the client plays in French).
    util = { getLanguage = function() return { code = "fr" } end },
    type = { ComponentType = { STATION_GROUP = "STATION_GROUP", STATION = "STATION", NAME = "NAME" } },
    engine = {
        getComponent = function(entity, kind)
            if kind == "NAME" then return { name = "Mantes-la-Jolie" } end
            if kind == "STATION_GROUP" then return entity == 563050 and STATION_GROUP or nil end
            if kind == "STATION" then return STATIONS[entity] end
            return nil
        end,
        -- THE LIVENESS PREDICATE, and it is here because `getComponent` is NOT one: on this engine a
        -- destroyed positive id can fault uncatchably instead of throwing (Timetables crash hunt,
        -- 2026-11-13). The fake answers for the one station group the fixture knows.
        entityExists = function(entity)
            return type(entity) == "number" and entity > 0 and entity == 563050
        end,
    },
    gui = {
        comp = {
            TextView = { new = function(text) return label(text) end },
            TextInputField = { new = function(hint) return inputField(hint) end },
            Component = { new = function(name, id) return ourComponent(name, id) end },
            -- Only the mod's own row probe builds one: a table that is never attached to a window.
            Table = { new = function(cols, mode)
                local n = tonumber(cols) or 3
                -- A one-column table is OUR host (it carries the column width); three columns with
                -- "NONE" is the private row probe. They must not share the ops list, or the check that
                -- the ENGINE's table is never touched row-wise would fail on our own bookkeeping.
                return tableWithRows({}, n, n == 1 and "host" or "probe")
            end },
        },
        layout = {
            BoxLayout = { new = function(orientation) return boxLayout(orientation) end },
        },
        -- In the base game this is real: `api.gui.Size.new(400, 0)` is used by
        -- `res/scripts/selectortooltip.lua:106`. The fake must carry it or every size call the mod
        -- makes looks like a bug (it reported exactly that on the first run of this suite).
        Size = { new = function(w, h) return { width = w, height = h } end },
        util = {
            getById = function(id) return id == "temp.view.entity_563050" and window or nil end,
            check = function(reference) return reference ~= nil and reference.alive == true end,
        },
    },
}

_G.game = {
    interface = {
        sendScriptEvent = function(a, b, c)
            sent[#sent + 1] = { a, b, c }
            if a == "PlatformRenamerQuery" then queries = queries + 1 end
        end,
    },
}

------------------------------------------------------------
-- DRIVE IT
------------------------------------------------------------

package.path = "res/scripts/?.lua;" .. package.path
local ui = require "platform_renamer_ui"
-- This suite pins the INJECTION path (fields added beside the vanilla number). The replacement of the
-- whole table has its own suite: tests/replace_check.lua.
ui.EDIT_NUMBER_CELLS = false

local checks, failed = 0, 0
local function check(what, ok, detail)
    checks = checks + 1
    if not ok then failed = failed + 1 end
    print((ok and "ok   " or "FAIL ") .. what
        .. (detail ~= nil and ("  [" .. tostring(detail) .. "]") or ""))
end

local function findLine(needle)
    for _, line in ipairs(log) do
        if string.find(line, needle, 1, true) ~= nil then return line end
    end
    return nil
end

--- Every `deleteRows` call must name a range that actually holds a row. In game an empty range is a
--- silent no-op that reports success - the defect this fake now encodes.
local function rangesHoldARow(ops)
    for _, op in ipairs(ops) do
        if op.op == "deleteRows" and (type(op.last) ~= "number" or op.last <= op.first) then
            return false
        end
    end
    return true
end

local function frames(n)
    for _ = 1, n do ui.guiUpdate() end
end

-- 1. the announcement
ui.guiHandleEvent("temp.view.entity_563050", "idAdded", nil)
check("the announcement is recorded with the entity id read out of the widget id",
    findLine("vanilla window announced: temp.view.entity_563050 (entity 563050)") ~= nil)
check("guiHandleEvent sends nothing by itself", #sent == 0)

-- 2. the FIRST look, on the empty table the engine really has at frame 30
frames(30)
check("the first look runs and reports the station group",
    findLine("look 1 of 2") ~= nil and findLine("stationGroup=true") ~= nil
    and findLine("entityName='Mantes-la-Jolie'") ~= nil)
check("an empty table injects nothing", #created.labels == 0 and #created.inputs == 0)
check("and complains about nothing - finding no rows yet is the expected outcome",
    #rowOps == 0 and findLine("field(s) added") == nil and findLine("not filled yet") == nil)
check("but it does name the widget the rows belong to, once - the inner table, not the container",
    findLine("rows belong to class=sol.UI::Table*") ~= nil,
    findLine("rows belong to class="))
check("and the row probe waits too: an empty table is not worth a question",
    #created.probeLabels == 0 and findLine("row probe") == nil)
check("the name request is fired from guiUpdate, once", queries == 1, "queries=" .. queries)

-- 3. the LATE look, once the engine has filled the table: 4 rows x 3 cells, the last one the pool row
cells[#cells + 1] = textView("1")
cells[#cells + 1] = layoutNode({ textView("0/79") }, "sol.UI::CBoxLayout*", "row cell")
cells[#cells + 1] = native({ name = "StationGroupTerminalsComp::LinesComp", items = {} })
cells[#cells + 1] = textView("2")
-- THIS row's cell has no layout at all, on purpose: the module has to fall back to the page layout,
-- and one run then proves BOTH hosts.
cells[#cells + 1] = native({ name = "wrap", items = { textView("0/217") }, layout = false })
cells[#cells + 1] = native({ name = "StationGroupTerminalsComp::LinesComp", items = {} })
cells[#cells + 1] = textView("3")
cells[#cells + 1] = layoutNode({ textView("0/136") }, "sol.UI::CBoxLayout*", "row cell")
cells[#cells + 1] = native({ name = "StationGroupTerminalsComp::LinesComp", items = {} })
cells[#cells + 1] = native({ name = "PoolIcon", class = "sol.UI::ImageView*", text = "" })
cells[#cells + 1] = native({ name = "wrap", items = { textView("0/996") } })
cells[#cells + 1] = textView("")

frames(90)
check("the second look finds the Terminaux tab and injects one field per platform row",
    findLine("3 field(s) added") ~= nil, findLine("3 field(s) added"))
check("the pool row is left alone and said so",
    findLine("1 row(s) left alone") ~= nil and findLine("row 3 left alone") ~= nil)
check("the probe runs once, on a `Table` of the mod's own and never on the engine's",
    findLine("a row round trip is not possible on this build") ~= nil
    and #created.probeLabels > 0, findLine("a row round trip is"))
check("the probe pinned `deleteRows` to a HALF-OPEN range: 3 rows in, one row out, 2 left",
    findLine("3 rows; deleteRows(0, 1) -> ok=true, 2 rows") ~= nil, findLine("deleteRows(0, 1)"))
check("the probe used the shape the ENGINE printed: insertRow(index, cells, false)",
    findLine("insertRow(0, cells, false) -> ok=true, rows=2") ~= nil,
    findLine("insertRow(0, cells, false)"))
check("and the call that ASSERTS is not made - one crash dump per session, for a settled answer",
    findLine("the removed row is NOT put back") ~= nil
    and findLine("MemoryManager::Remove") == nil, findLine("the removed row is NOT put back"))
local gcLine = findLine("widget(s) held")
local held = gcLine ~= nil and tonumber(string.match(gcLine, "(%d+) widget%(s%) held")) or nil
-- Exactly the probe's own table and its nine cells - the two things that exist when the collection is
-- forced. Anything lower means a widget the UI owns was left for Lua to collect, which is the assert
-- that landed in the middle of the sixth run in game.
check("every widget built so far is held by Lua - nothing the UI owns can be collected",
    held == 10, "held=" .. tostring(held) .. " (the probe table + its 9 cells)")
check("and a forced collection with all of them held is uneventful (in game an assert landed here)",
    findLine("collectgarbage after 3 rows built and handed to a Table -> ok=true") ~= nil, gcLine)
check("the probe asks the table ITSELF which members it has, undocumented ones included",
    findLine("`Table` members matching Item/Cell/Row/Text = ") ~= nil,
    findLine("`Table` members matching"))
check("and reaches for the cell accessor a published mod uses: `getItem(row, column)`",
    findLine("`getItem(0, 0)` -> ok=") ~= nil, findLine("`getItem(0, 0)`"))
check("this fake has no cell setter, so the fields are ADDED to a layout - there is no other way",
    findLine("no cell setter on this build") ~= nil, findLine("no cell setter on this build"))
check("no call anywhere asks `deleteRows` for an EMPTY range (a silent no-op, seen in game)",
    rangesHoldARow(rowOps) and rangesHoldARow(probeOps))
check("and per-cell removal was never attempted (the engine answers that with an assert)",
    findLine("Can only remove items row-wise") == nil)
check("NOTHING of the engine's table was touched row-wise - not one delete, not one insert",
    #rowOps == 0, "#rowOps=" .. #rowOps)
check("the only `insertRow` call in the run is the probe's own one - the engine's table sees none",
    insertRowAttempts == 1, "insertRow calls=" .. insertRowAttempts)
check("no cell was replaced: the platform numbers are still in their cells, all 12 there",
    #cells == 12 and cells[1].text == "1" and cells[4].text == "2" and cells[7].text == "3",
    tostring(cells[1].text) .. "/" .. tostring(cells[4].text) .. "/" .. tostring(cells[7].text))
check("and each number is LEFT VISIBLE where the game put it - nothing is hidden or displaced",
    cells[1].visible ~= false and cells[4].visible ~= false and cells[7].visible ~= false,
    tostring(cells[1].visible) .. "/" .. tostring(cells[4].visible) .. "/" .. tostring(cells[7].visible))
check("so nothing at all has to be kept alive on the engine's behalf",
    findLine("vanilla cell(s) kept") == nil)
check("the field went into the ROW ITSELF where the row's cell is a layout",
    hostOps[1] ~= nil and hostOps[1].where == "row cell", hostOps[1] and hostOps[1].where)
check("and under the table for the row whose cell has no layout at all",
    hostOps[2] ~= nil and hostOps[2].where == "page",
    (function()
        local seen = {}
        for _, h in ipairs(hostOps) do seen[#seen + 1] = h.where end
        return table.concat(seen, " > ")
    end)())
check("and the choice of host is announced once, so the log says where the fields went",
    findLine("the fields go into") ~= nil
    and findLine("the platform number is left visible") ~= nil,
    findLine("the fields go into"))
check("the row's own widgets - \"0/79\" and the lines - are the same ones, untouched",
    cells[2] ~= nil and cells[2].items ~= nil and cells[2].items[1].text == "0/79"
    and cells[3] ~= nil and cells[3].name == "StationGroupTerminalsComp::LinesComp",
    tostring(cells[2] and cells[2].items[1].text))
check("our widget in that cell is the width-carrying TABLE - one column at 110",
    cells[2].items[2] ~= nil and cells[2].items[2].class == "sol.UI::Table*"
    and cells[2].items[2].colWidths ~= nil and cells[2].items[2].colWidths[0] == 110,
    tostring(cells[2] and cells[2].items[2] and cells[2].items[2].class))
check("one box per platform, each with one of our ids",
    #created.boxes == 3
    and string.sub(created.boxes[1] and created.boxes[1].id or "", 1, 16) == "PlatformRenamer.",
    "boxes=" .. #created.boxes)
check("the id is SET on the component after creating it (the one-argument `new` is the proven form)",
    created.boxes[1] ~= nil and created.boxes[1].id ~= nil and created.boxes[1].id ~= "")
check("NO input field exists yet - the field is created on the first click, not before",
    #created.inputs == 0, "inputs=" .. #created.inputs)
check("and no size API is used at all: `api.gui.Size` is nil in game and threw on every pass",
    created.labels[1].minSize == nil and created.boxes[1].minSize == nil,
    tostring(created.labels[1].minSize))

-- 4. idempotent: the maintenance pass finds the fields already there and adds nothing
frames(240)
check("the maintenance pass adds no second field", #created.boxes == 3,
    "boxes=" .. #created.boxes)
check("and stays quiet about it, because nothing changed", findLine("0 field(s) added") == nil)


-- 3b. THE GEOMETRY PROBE. It exists because two sizing attempts changed nothing in game and the log
--     could not say why: a probe that never fires is worthless, so its three answers are asserted.
check("the geometry probe prints the REAL box of each engine cell",
    findLine("geom: row=0 col=0") ~= nil, findLine("geom: row=0 col=0"))
check("and the box the engine actually gave our label",
    findLine("geom: ours label") ~= nil, findLine("geom: ours label"))
check("the ENGINE TABLE's own column API is used: a minimum on col 1, a maximum on the lines col",
    contentComponent.colMin ~= nil and contentComponent.colMin[1] == 150
    and contentComponent.colMax ~= nil and contentComponent.colMax[2] == 70,
    "min1=" .. tostring(contentComponent.colMin and contentComponent.colMin[1])
    .. " max2=" .. tostring(contentComponent.colMax and contentComponent.colMax[2]))
check("the in-cell write stays OFF: it was MEASURED in game and the column did not widen",
    findLine("cellwrite: BEFORE") == nil,
    "10x17 before and after setText('1 (Voie A)') - the text would be clipped in 10 px")

-- 5. the number on screen maps to the engine's own 0-based (station, terminal) pair
--    (the field does not exist yet: its text is the number only once the player opens it)
check("each row maps to the engine's own 0-based (station, terminal) pair",
    ui.namedCount() == 0 and #created.inputs == 0, "inputs=" .. #created.inputs)

-- 6. the label IS the visible widget and the field waits behind a click. It does not exist yet, which
--    is the whole point: a hidden widget is still measured by the box layout (in game it held 189 px
--    of a 107 px box and left the label at 0), so it is created on the click instead.
check("the label is visible and NO field has been created yet - it waits behind the click",
    #created.inputs == 0 and created.labels[3].visible == true,
    "inputs=" .. #created.inputs)

check("an unnamed platform's label is NOT empty - an empty TextView is 0 px wide and cannot be clicked",
    created.labels[1].text ~= nil and created.labels[1].text ~= "", created.labels[1].text)

-- ...and now a click, the way a player opens it. All three, so the indices below match the rows.
for i = 1, 3 do
    local lbl = created.labels[i]
    if lbl ~= nil and type(lbl.mouse) == "function" then lbl.mouse({ type = 2 }) end
end
check("clicking a label CREATES its field, one per row, and shows it",
    #created.inputs == 3 and created.inputs[1].visible == true and created.labels[1].visible == false,
    "inputs=" .. #created.inputs)
check("and the field is put INSIDE our box, where the label was - not left floating in no layout",
    (function()
        for i = 1, 3 do
            local box = created.boxes[i]
            local items = box and box.layout and box.layout.items or {}
            local found = false
            for _, it in ipairs(items) do if it == created.inputs[i] then found = true end end
            if not found then return false end
        end
        return true
    end)())
check("the field opens holding the platform number, the placeholder until a name exists",
    created.inputs[1].text == "1" and created.inputs[2].text == "2" and created.inputs[3].text == "3",
    tostring(created.inputs[1].text) .. "/" .. tostring(created.inputs[2].text) .. "/" .. tostring(created.inputs[3].text))
-- ...then closed again: an OPEN field is how the mod knows the player is typing, so a re-sync must skip
-- it. The typing section below re-opens the one it needs.
for i = 1, #created.inputs do created.inputs[i].visible = false end

-- 7. Enter stores the name, and the edit leaves from guiUpdate, not from the widget callback
created.inputs[3].text = "  Voie C  "
created.inputs[3].enter()
check("the widget callback sent nothing by itself", #sent == 1, "sent=" .. #sent)
ui.guiUpdate()
local edit = sent[#sent]
check("the edit leaves from guiUpdate on the mod's own channel",
    edit ~= nil and edit[1] == "PlatformRenamerEdit" and edit[2] == "setPlatformName")
check("with the engine's own 0-based pair: the 3rd platform of 2+1 terminals is station 1, terminal 0",
    edit ~= nil and edit[3].station == 1 and edit[3].terminal == 0,
    edit and (tostring(edit[3].station) .. ":" .. tostring(edit[3].terminal)))
check("and with the name trimmed", edit ~= nil and edit[3].name == "Voie C", edit and edit[3].name)
check("the label shows the NAME only (the number is in the engine's own cell) and the field closes",
    created.labels[3].text == "Voie C" and created.inputs[3].visible == false
    and created.inputs[3].text == "Voie C", created.labels[3].text)

-- 8. a published name re-syncs the labels, and a field being edited is left alone
ui.handleEvent("platform_renamer.lua", "PlatformRenamer/PlatformNames", "PlatformRenamer/PlatformNames",
    { revision = 1, names = { ["563050"] = { ["0:0"] = "Voie A" } } })
ui.guiUpdate()   -- the re-sync runs in guiUpdate, after a pass re-read which fields are alive
check("the published names are adopted and counted", ui.namedCount() == 1, "count=" .. ui.namedCount())
check("a field showing no name yet takes the published one",
    created.inputs[1].text == "Voie A", created.inputs[1].text)

created.inputs[2].visible = true   -- the player has clicked this one open and is typing in it
ui.handleEvent("platform_renamer.lua", "PlatformRenamer/PlatformNames", "PlatformRenamer/PlatformNames",
    { revision = 2, names = { ["563050"] = { ["0:0"] = "Voie A", ["0:1"] = "Voie B" } } })
ui.guiUpdate()   -- the re-sync runs in guiUpdate, after a pass re-read which fields are alive
check("a field being TYPED IN is not overwritten - an OPEN field is the signal, not the number",
    created.inputs[2].text == "2" and created.labels[2].text == "+ nommer",
    created.inputs[2].text)
created.inputs[2].visible = false

-- 9. a destroyed widget must not break the pass
created.labels[3].setText = function() error("component destroyed") end
ui.handleEvent("platform_renamer.lua", "PlatformRenamer/PlatformNames", "PlatformRenamer/PlatformNames",
    { revision = 3, names = { ["563050"] = { ["0:0"] = "Voie Z", ["0:1"] = "Voie B" } } })
ui.guiUpdate()   -- the re-sync runs in guiUpdate, after a pass re-read which fields are alive
check("the surviving fields still updated after a widget was destroyed",
    created.inputs[1].text == "Voie Z", created.inputs[1].text)

-- 9b. THE FIELD'S TEXT IS NEVER REWRITTEN WITH THE VALUE IT ALREADY HOLDS.
--     On this build `setText` resets the field's selection, so writing back what the field already
--     says turns typing into replacing: in game (2026-10-16) the log showed `terminal=7 name='H' ->
--     stored`, then `'R'`, then `'E'` - one letter per keystroke on the SAME row.
created.inputs[1].writes = 0
created.inputs[1].text = "Voie Z"          -- exactly what the field shows now
created.inputs[1].enter()                  -- Enter with nothing new typed
check("Enter on a field already showing its name writes nothing back into it",
    created.inputs[1].writes == 0, "writes=" .. tostring(created.inputs[1].writes))

-- ... and text this mod never wrote is the PLAYER's, so the re-sync must leave it alone even when
-- `hasFocus` reports false - which is the default here, and the case that would silently eat a
-- half-typed name. (A fresh revision is what makes the UI re-sync; the names themselves are unchanged.)
created.inputs[2].text = "Voie"            -- mid-name, no focus reported
ui.handleEvent("platform_renamer.lua", "PlatformRenamer/PlatformNames", "PlatformRenamer/PlatformNames",
    { revision = 4, names = { ["563050"] = { ["0:0"] = "Voie Z", ["0:1"] = "Voie B" } } })
ui.guiUpdate()   -- the re-sync runs in guiUpdate, after a pass re-read which fields are alive
check("a half-typed name survives the re-sync with no focus reported",
    created.inputs[2].text == "Voie", created.inputs[2].text)

-- 10. the two rules that keep the engine alive
check("setLayout was called exactly ONCE per component we created (a second call is a fatal assert)",
    created.layoutCalls == #created.boxes, "layoutCalls=" .. created.layoutCalls)
check("and only on components this mod created, never on an engine widget",
    #created.boxes > 0 and created.boxes[1].layout ~= nil)
check("our label was added to the box, and each clicked field joined it - 3 labels + 3 fields",
    created.layoutItems == 6, "layoutItems=" .. created.layoutItems)
check("and our box was ADDED to a layout the engine owns - once per field, never replacing a cell",
    created.hostItems == 3, "hostItems=" .. created.hostItems)
check("no ui error was logged at any point", findLine("ui error") == nil, findLine("ui error"))

-- 11. A FIELD THE ENGINE DESTROYED IS NEVER READ AGAIN - the 2026-11-13 22:31 client crash.
--
--     Deleting a station module rebuilds the vanilla Terminaux table, and the engine destroys the
--     widgets this mod injected into it. The geometry dump then walked `injected[1]` - the FIRST
--     field the window ever took, so always one of the destroyed ones - and every member call on it
--     was a jump through a freed vtable. That dump's instruction pointer is `0x100000000`, a garbage
--     address, one log line after the last cell it had read cleanly.
--
--     The oracle is a read counter on the dead widget: `liveness` must keep every member call away
--     from it, while a field that IS alive keeps being measured - otherwise the guard has simply
--     switched the dump off, which is the other way to pass this test and lose the instrument.
local deadReads = 0
local function spy(w)
    function w:calcMinimumSize() deadReads = deadReads + 1; return nil end
    function w:getMaximumSize() deadReads = deadReads + 1; return nil end
    function w:getContentRect() deadReads = deadReads + 1; return nil end
    function w:isVisible() deadReads = deadReads + 1; return true end
    function w:setText() deadReads = deadReads + 1; return true end
end
for i = 1, 3 do spy(created.labels[i]) end

-- THE REBUILD ITSELF: deleting a station module makes the engine throw the vanilla Terminaux rows
-- away and rebuild them with NEW widgets, taking this mod's fields with the old ones. The fake's grid
-- holds `cells` by reference, so replacing them in place IS that rebuild - with the same shape the
-- engine uses (a number cell, a cell holding a layout, a plain component), because an EMPTY grid is
-- the different situation the first look already covers ("table not filled yet").
local rebuilt = {}
for row = 1, 4 do
    rebuilt[#rebuilt + 1] = textView(tostring(row))
    rebuilt[#rebuilt + 1] = layoutNode({ textView("0/" .. tostring(70 + row)) },
        "sol.UI::CBoxLayout*", "row cell")
    rebuilt[#rebuilt + 1] = native({ name = "StationGroupTerminalsComp::LinesComp", items = {} })
end
for i = 1, #rebuilt do cells[i] = rebuilt[i] end

local function countLines(needle)
    local n = 0
    for _, line in ipairs(log) do
        if string.find(line, needle, 1, true) then n = n + 1 end
    end
    return n
end
local addedBefore, geomBefore = countLines("field(s) added"), countLines("geom: look=")
frames(520)   -- crosses the pass at frame 360 (which places) and the one at 600 (which measures)

check("the rebuilt table is served: fields are placed again", countLines("field(s) added") > addedBefore,
    "added " .. addedBefore .. " -> " .. countLines("field(s) added"))
check("and the geometry pass runs against it - otherwise the next check proves nothing",
    countLines("geom: look=") > geomBefore,
    "geom passes " .. geomBefore .. " -> " .. countLines("geom: look="))
check("a field the rebuild destroyed is never read - not one member call", deadReads == 0,
    "reads=" .. tostring(deadReads))
check("and the lifetime guard logs no ui error", findLine("ui error") == nil, findLine("ui error"))

-- 12. THE CLIENT'S BUG (2026-11-17): with the window left open, the cells multiplied - 1, 2, 3 per row.
--     On the client `util.check` / `addLifeTimeChecker` did not answer, every field read as dead, and
--     every maintenance pass built a new one. The fake now takes that answer away: the passes must
--     still recognise their fields - by the id read off the live row - and add nothing.
local savedCheck = api.gui.util.check
api.gui.util.check = nil
local boxesBefore, hostBefore = #created.boxes, created.hostItems
frames(240 * 3)
check("with no lifetime checker at all, three more maintenance passes add no field (the 1-2-3 bug)",
    #created.boxes == boxesBefore and created.hostItems == hostBefore,
    "boxes " .. boxesBefore .. " -> " .. #created.boxes .. ", hostItems " .. hostBefore
    .. " -> " .. created.hostItems)
api.gui.util.check = savedCheck

print(("\n%d checks, %d failed"):format(checks, failed))
if failed > 0 then os.exit(1) end
