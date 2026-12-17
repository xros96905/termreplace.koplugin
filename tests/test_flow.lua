-- Runs main.lua with stand-ins for KOReader's widgets: luajit tests/test_flow.lua
-- Checks the flows (what is asked, changed and remembered), not the looks.
package.path = "termreplace.koplugin/?.lua;" .. package.path

local function copy(t)
    if type(t) ~= "table" then return t end
    local r = {}
    for k, v in pairs(t) do r[k] = copy(v) end
    return r
end

-- ------------------------------------------------------------ fake KOReader
local files = {}      -- archives: path -> { { path, content } }
local queue, shown, stores, settings = {}, {}, {}, {}
local stop_next = false

local function widget(kind)
    return { new = function(_self, o)
        o.kind = kind
        function o:addWidget() end
        function o:onShowKeyboard() end
        function o:getFields() return self.answers end
        function o:getInputText() return self.answer end
        function o:switchItemTable() end
        return o
    end }
end
for _, m in ipairs{ "ButtonDialog", "CheckButton", "ConfirmBox", "InfoMessage", "InputDialog", "Menu",
        "MultiConfirmBox", "MultiInputDialog" } do
    package.preload["ui/widget/" .. m:lower()] = function() return widget(m) end
end
local UIManager = {}
function UIManager:show(w) shown[#shown + 1] = w end
function UIManager:close() end
function UIManager:nextTick(fn) queue[#queue + 1] = fn end
package.preload["ui/uimanager"] = function() return UIManager end
package.preload["ui/trapper"] = function()
    return {
        wrap = function(_self, fn) assert(coroutine.resume(coroutine.create(function()
            local ok, err = xpcall(fn, debug.traceback)
            if not ok then error(err, 0) end
        end))) end,
        info = function() return not stop_next end,
        clear = function() end,
        setPausedText = function() end,
    }
end
package.preload["ui/event"] = function() return { new = function() return {} end } end
package.preload["ui/widget/container/widgetcontainer"] = function()
    return { extend = function(_self, o) o.__index = o return o end }
end
package.preload["libs/libkoreader-lfs"] = function() return {} end
package.preload["logger"] = function() return { warn = function(...) print("WARN", ...) end } end
package.preload["util"] = function()
    return { tableDeepCopy = copy, makePath = function() end, cleanupSelectedText = function(s) return s end }
end
package.preload["gettext"] = function()
    return setmetatable({ ngettext = function(a, b, n) return n == 1 and a or b end },
        { __call = function(_self, s) return s end })
end
package.preload["ffi/util"] = function()
    return { template = function(s, ...)
        local args = { ... }
        return (s:gsub("%%([1-9])", function(i) return tostring(args[tonumber(i)]) end))
    end }
end
package.preload["docsettings"] = function()
    return { getSidecarDir = function(_self, f) return f .. ".sdr" end }
end
local function store(data)
    return {
        data = data,
        readSetting = function(self, k) return self.data[k] end,
        saveSetting = function(self, k, v) self.data[k] = v end,
        delSetting = function(self, k) self.data[k] = nil end,
        flush = function() end,
        isTrue = function(self, k) return self.data[k] == true end,
    }
end
package.preload["luasettings"] = function()
    return { open = function(_self, p) stores[p] = stores[p] or store({}) return stores[p] end }
end
package.preload["ffi/archiver"] = function()
    local R, W = {}, {}
    R.__index, W.__index = R, W
    function R:new() return setmetatable({}, R) end
    function R:open(p) self.f = files[p] return self.f ~= nil end
    function R:iterate()
        local i = 0
        return function()
            i = i + 1
            local e = self.f[i]
            if e then return { path = e.path, size = #e.content, mode = "file", index = i } end
        end
    end
    function R:extractToMemory(i) return self.f[i].content end
    function R:close() end
    function W:new() return setmetatable({ out = {} }, W) end
    function W:open(p) self.p = p return true end
    function W:setZipCompression() return true end
    function W:addFileFromMemory(p, c) table.insert(self.out, { path = p, content = c }) return true end
    function W:close() files[self.p] = self.out end
    return { Reader = R, Writer = W }
end
os.rename = function(a, b) files[b], files[a] = files[a], nil return true end
os.remove = function(p) files[p] = nil return true end
local real_time, tick = os.time, 0
os.time = function() tick = tick + 1 return real_time() + tick end -- every update is due
G_reader_settings = store(settings)

local Edit = require("termreplace_epubedit")
Edit.fileExists = function(p) return files[p] ~= nil end
Edit.copyFile = function(a, b) files[b] = copy(files[a]) return true end
local Plugin = require("main")

-- ------------------------------------------------------------ helpers
local BOOK = "/novel.epub"
local plugin, reloads
local function open(text)
    files, stores, shown, queue, reloads = { [BOOK] = { { path = "c1.xhtml", content = text } } }, {}, {}, {}, 0
    settings.termreplace_backup = nil
    local ui = {
        document = { file = BOOK }, doc_settings = store({}),
        menu = { registerToMainMenu = function() end },
        handleEvent = function() end,
        reloadDocument = function() reloads = reloads + 1 end,
    }
    plugin = setmetatable({ ui = ui }, Plugin)
    plugin:init()
end
local function text() return files[BOOK][1].content end
local function run()
    while #queue > 0 do table.remove(queue, 1)() end
end
local function last(kind)
    run()
    local w = shown[#shown]
    assert(w and w.kind == kind, "expected " .. kind .. ", got " .. tostring(w and w.kind) .. ": " .. tostring(w and w.text))
    return w
end
local function ok() last("ConfirmBox").ok_callback() run() end
-- tick the rows with the given numbers (all others off) and apply
local function pick(...)
    local menu = last("Menu")
    local want = {}
    for _, i in ipairs{ ... } do want[i] = true end
    for i, item in ipairs(menu.item_table) do
        if (item.text:sub(1, 3) == "✓") ~= (want[i] or false) then menu:onMenuSelect(item) end
    end
    menu:onLeftButtonTap()
    last("ButtonDialog").buttons[3][1].callback()
    run()
end
local function glossary() return plugin:getGlossary() end
local function replace(find, new, opts, extra)
    local rule = { find = find, replace = new }
    for k, v in pairs(extra or {}) do rule[k] = v end
    plugin:startReplace(rule, opts or {})
end

local passed, failed = 0, 0
local function test(name, fn)
    local good, err = xpcall(fn, debug.traceback)
    if good then passed = passed + 1 else failed = failed + 1 print("FAIL " .. name .. "\n  " .. tostring(err)) end
end
local function eq(a, b)
    if a ~= b then error("expected: " .. tostring(b) .. "\n  actual:   " .. tostring(a), 2) end
end

-- ------------------------------------------------------------ flows
test("replace everywhere, then change back", function()
    open("<p>Lin, Foo, Foo</p>")
    replace("Foo", "Lin")
    assert(last("ConfirmBox").text:find("This changes 2 places in this book.", 1, true))
    ok()
    eq(text(), "<p>Lin, Lin, Lin</p>"); eq(reloads, 1); eq(#glossary(), 1)
    plugin:withRecordedPlaces(glossary()[1])
    last("MultiConfirmBox").choice2_callback() run()
    eq(text(), "<p>Lin, Foo, Foo</p>"); eq(#glossary(), 0)
end)

test("dialog: empty new term and wildcard option", function()
    open("<p>End. visit a.com now</p><p>visit b.com now</p>")
    plugin:showReplaceDialog("x")
    local d = last("MultiInputDialog")
    d.answers = { "visit * now", "" }
    d.buttons[1][2].callback() -- option off: * is literal
    assert(last("InfoMessage").text:find("doesn't appear", 1, true))
    replace("visit * now", "", {}, { wildcard = true })
    eq(#last("Menu").item_table, 2)
    pick(1)
    assert(last("ConfirmBox").text:find("This removes 1 of 2 places", 1, true))
    ok()
    eq(text(), "<p>End. </p><p>visit b.com now</p>")
    eq(glossary()[1].wildcard, true)
    plugin:withRecordedPlaces(glossary()[1])
    ok()
    eq(text(), "<p>End. visit a.com now</p><p>visit b.com now</p>"); eq(#glossary(), 0)
end)

test("choose places, change some back, then the rest", function()
    open("<p>Foo. Foo. Foo.</p>")
    replace("Foo", "Lin", { choose = true })
    pick(1, 3) ok()
    eq(text(), "<p>Lin. Foo. Lin.</p>"); eq(glossary()[1].partial, true)
    plugin:withRecordedPlaces(glossary()[1])
    last("MultiConfirmBox").choice1_callback()
    pick(2)
    eq(text(), "<p>Lin. Foo. Foo.</p>"); eq(#glossary(), 1)
    plugin:withRecordedPlaces(glossary()[1])
    last("MultiConfirmBox").choice2_callback() run()
    eq(text(), "<p>Foo. Foo. Foo.</p>"); eq(#glossary(), 0)
end)

test("another term for some places makes two entries, both undoable", function()
    open("<p>Foo. Foo.</p>")
    replace("Foo", "Lin") ok()
    plugin:withRecordedPlaces(glossary()[1], "Fan")
    last("MultiConfirmBox").choice1_callback()
    pick(1)
    eq(text(), "<p>Fan. Lin.</p>"); eq(#glossary(), 2)
    for _ = 1, 2 do
        plugin:withRecordedPlaces(glossary()[1])
        last("MultiConfirmBox").choice2_callback() run()
    end
    eq(text(), "<p>Foo. Foo.</p>"); eq(#glossary(), 0)
end)

test("entry without places: some chosen keeps it, all removes it", function()
    open("<p>Lin. Lin.</p>")
    plugin:saveGlossary({ { find = "Foo", replace = "Lin" } })
    plugin:withRecordedPlaces(glossary()[1])
    last("InfoMessage").dismiss_callback()
    pick(1)
    eq(text(), "<p>Foo. Lin.</p>"); eq(#glossary(), 1)
    plugin:withRecordedPlaces(glossary()[1])
    last("InfoMessage").dismiss_callback()
    pick(1)
    eq(text(), "<p>Foo. Foo.</p>"); eq(#glossary(), 0)
end)

test("restore keeps entries from before the backup", function()
    open("<p>Foo Bar</p>")
    replace("Foo", "Lin") ok()
    replace("Bar", "Fan", { backup = true }) ok()
    eq(text(), "<p>Lin Fan</p>"); eq(#glossary(), 2)
    plugin:confirmRestore() ok()
    eq(text(), "<p>Lin Bar</p>"); eq(#glossary(), 1); eq(glossary()[1].find, "Foo")
    plugin:withRecordedPlaces(glossary()[1])
    last("MultiConfirmBox").choice2_callback() run()
    eq(text(), "<p>Foo Bar</p>")
end)

test("re-apply glossary skips entries that need choosing", function()
    open("<p>Foo Foo by a.com</p>")
    plugin:saveGlossary({ { find = "Foo", replace = "Lin" }, { find = "by *", replace = "", wildcard = true } })
    plugin:reapplyAll()
    assert(last("ConfirmBox").text:find("1 entry was skipped", 1, true))
    ok()
    eq(text(), "<p>Lin Lin by a.com</p>")
    plugin:reapplyAll()
    assert(last("InfoMessage").text:find("Nothing to change", 1, true))
end)

test("stopping while updating changes nothing", function()
    open("<p>Foo</p>")
    replace("Foo", "Lin")
    local box = last("ConfirmBox")
    stop_next = true
    box.ok_callback() run()
    stop_next = false
    assert(last("InfoMessage").text:find("wasn't changed", 1, true))
    eq(text(), "<p>Foo</p>"); eq(#glossary(), 0); eq(reloads, 0)
end)

test("menus build", function()
    open("<p>Foo</p>")
    replace("Foo", "") ok()
    local items = {}
    plugin:addToMainMenu(items)
    local sub = items.termreplace.sub_item_table_func()
    eq(sub[2].sub_item_table_func()[1].text, "Remove “Foo”")
    plugin:showEntryActions(1)
    eq(last("ButtonDialog").buttons[2][1].enabled, false)
end)

print(string.format("%d passed, %d failed", passed, failed))
os.exit(failed == 0 and 0 or 1)
