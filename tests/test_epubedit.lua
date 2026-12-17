-- Run from the repo root:  luajit tests/test_epubedit.lua
package.path = "termreplace.koplugin/?.lua;" .. package.path

-- Fake ffi/archiver so prepare/commit can run without KOReader.
local fake_archives = {}
package.preload["ffi/archiver"] = function()
    local Reader, Writer = {}, {}
    Reader.__index, Writer.__index = Reader, Writer
    function Reader:new() return setmetatable({}, Reader) end
    function Reader:open(path)
        self.files = fake_archives[path]
        return self.files ~= nil
    end
    function Reader:iterate()
        local i = 0
        return function()
            i = i + 1
            local f = self.files[i]
            if f then
                self.current = f
                return { path = f.path, mode = f.mode or "file", size = #f.content }
            end
        end
    end
    function Reader:extractToMemory(path)
        assert(self.current.path == path, "extract of non-current entry")
        return self.current.content
    end
    function Reader:close() end
    function Writer:new() return setmetatable({ files = {}, comp = {} }, Writer) end
    function Writer:open(path) self.path = path return true end
    function Writer:setZipCompression(m) self.mode = m return true end
    function Writer:addFileFromMemory(p, c)
        table.insert(self.files, { path = p, content = c })
        self.comp[p] = self.mode
        return true
    end
    function Writer:close()
        fake_archives[self.path] = self.files
        fake_archives[self.path].comp = self.comp
    end
    return { Reader = Reader, Writer = Writer }
end
-- os.rename on fake paths
local real_rename = os.rename
os.rename = function(a, b)
    if fake_archives[a] then
        fake_archives[b] = fake_archives[a]
        fake_archives[a] = nil
        return true
    end
    return real_rename(a, b)
end

local Edit = require("termreplace_epubedit")

local passed, failed = 0, 0
local function test(name, fn)
    local ok, err = pcall(fn)
    if ok then passed = passed + 1 else failed = failed + 1; print("FAIL " .. name .. "\n  " .. tostring(err)) end
end
local function eq(actual, expected, msg)
    if actual ~= expected then
        error(string.format("%s\n  expected: %q\n  actual:   %q", msg or "", tostring(expected), tostring(actual)), 2)
    end
end
local function run(content, rule)
    return Edit.replaceInMarkup(content, Edit.buildMatcher(rule))
end

test("plain text replacement", function()
    local out, n = run("<p>Lin Feng met Lin Feng.</p>", { find = "Lin Feng", replace = "Lin Fan" })
    eq(out, "<p>Lin Fan met Lin Fan.</p>"); eq(n, 2)
end)

test("attributes and tag names untouched", function()
    local out, n = run([[<a title="Foo" href="Foo.xhtml">Foo</a>]], { find = "Foo", replace = "Bar" })
    eq(out, [[<a title="Foo" href="Foo.xhtml">Bar</a>]]); eq(n, 1)
end)

test("quoted > inside attribute", function()
    local out = run([[<img alt="a > Foo"/>Foo]], { find = "Foo", replace = "Bar" })
    eq(out, [[<img alt="a > Foo"/>Bar]])
end)

test("comments, CDATA, script and style untouched", function()
    local src = "<!-- Foo --><![CDATA[Foo]]><style>.Foo{}</style><script>var Foo;</script><p>Foo</p>"
    local out, n = run(src, { find = "Foo", replace = "Bar" })
    eq(out, "<!-- Foo --><![CDATA[Foo]]><style>.Foo{}</style><script>var Foo;</script><p>Bar</p>"); eq(n, 1)
end)

test("whole word skips longer words", function()
    local out, n = run("<p>Foo Foobar barFoo Foo_x Foo.</p>", { find = "Foo", replace = "Qux" })
    eq(out, "<p>Qux Foobar barFoo Foo_x Qux.</p>"); eq(n, 2)
end)

test("whole word off matches inside words", function()
    local _, n = run("<p>Foo Foobar</p>", { find = "Foo", replace = "Qux", whole_word = false })
    eq(n, 2)
end)

test("case insensitive (ASCII)", function()
    local out, n = run("<p>sect SECT Sect</p>", { find = "Sect", replace = "Clan", case_sensitive = false })
    eq(out, "<p>Clan Clan Clan</p>"); eq(n, 3)
end)

test("case sensitive by default", function()
    local _, n = run("<p>sect Sect</p>", { find = "Sect", replace = "Clan" })
    eq(n, 1)
end)

test("ampersand and angle brackets are escaped", function()
    local out, n = run("<p>Tom &amp; Jerry</p>", { find = "Tom & Jerry", replace = "A < B" })
    eq(out, "<p>A &lt; B</p>"); eq(n, 1)
end)

test("pattern magic characters are literal", function()
    local out, n = run("<p>50% (approx.) a.b</p>", { find = "50% (approx.)", replace = "half" })
    eq(out, "<p>half a.b</p>"); eq(n, 1)
    local _, n2 = run("<p>axb</p>", { find = "a.b", replace = "z", whole_word = false })
    eq(n2, 0)
end)

test("percent in replacement is literal", function()
    local out = run("<p>X</p>", { find = "X", replace = "100%1" })
    eq(out, "<p>100%1</p>")
end)

test("CJK terms match without word boundaries", function()
    local out, n = run("<p>林枫说：林枫来了</p>", { find = "林枫", replace = "林凡" })
    eq(out, "<p>林凡说：林凡来了</p>"); eq(n, 2)
end)

test("term ending in punctuation", function()
    local out, n = run("<p>Mr. Lin</p>", { find = "Mr.", replace = "Sir" })
    eq(out, "<p>Sir Lin</p>"); eq(n, 1)
end)

test("accented Latin terms", function()
    local out, n = run("<p>Zoë and Zoë's</p>", { find = "Zoë", replace = "Zoe" })
    eq(out, "<p>Zoe and Zoe's</p>"); eq(n, 2)
end)

test("text entry detection", function()
    eq(Edit.isTextEntry("OEBPS/Text/ch1.xhtml"), true)
    eq(Edit.isTextEntry("ch1.HTML"), true)
    eq(Edit.isTextEntry("toc.ncx"), true)
    eq(Edit.isTextEntry("content.opf"), false)
    eq(Edit.isTextEntry("styles/Foo.css"), false)
    eq(Edit.isTextEntry("images/cover.jpg"), false)
end)

test("prepare + commit: counts, order and compression", function()
    fake_archives["/book.epub"] = {
        { path = "META-INF/container.xml", content = "<container>Foo</container>" },
        { path = "mimetype", content = "application/epub+zip" },
        { path = "OEBPS/ch1.xhtml", content = "<p>Foo Foo</p>" },
        { path = "OEBPS/ch2.xhtml", content = "<p>none</p>" },
        { path = "OEBPS/toc.ncx", content = "<text>Foo</text>" },
        { path = "OEBPS/style.css", content = ".Foo{}" },
        { path = "OEBPS/empty.xhtml", content = "" },
    }
    local job = assert(Edit.prepare("/book.epub", { { find = "Foo", replace = "Bar" } }))
    eq(job.total, 3); eq(job.files, 2); eq(job.per_rule[1].count, 3)
    assert(Edit.commit(job, "/book.epub"))
    local out = fake_archives["/book.epub"]
    eq(out[1].path, "mimetype", "mimetype first")
    eq(out.comp["mimetype"], "store", "mimetype stored")
    eq(out.comp["OEBPS/ch1.xhtml"], "deflate")
    eq(#out, 7)
    local by = {}
    for _, f in ipairs(out) do by[f.path] = f.content end
    eq(by["OEBPS/ch1.xhtml"], "<p>Bar Bar</p>")
    eq(by["OEBPS/toc.ncx"], "<text>Bar</text>")
    eq(by["META-INF/container.xml"], "<container>Foo</container>", "non-text entries untouched")
    eq(by["OEBPS/style.css"], ".Foo{}")
end)

test("rules apply in order and count existing replacements", function()
    fake_archives["/b2.epub"] = { { path = "a.xhtml", content = "<p>A B</p>" } }
    local job = assert(Edit.prepare("/b2.epub", {
        { find = "A", replace = "B" },
        { find = "B", replace = "C" },
    }))
    eq(job.per_rule[1].count, 1); eq(job.per_rule[1].existing, 1)
    eq(job.per_rule[2].count, 2)
    eq(job.entries[1].content, "<p>C C</p>")
end)

test("copyFile and backupOnce", function()
    local dir = os.tmpname()
    os.remove(dir)
    local src = dir .. "-book.epub"
    local f = assert(io.open(src, "wb")); f:write("original"); f:close()
    assert(Edit.backupOnce(src))
    f = assert(io.open(src, "wb")); f:write("edited"); f:close()
    assert(Edit.backupOnce(src)) -- must not overwrite the first backup
    f = assert(io.open(Edit.backupPath(src), "rb")); eq(f:read("*a"), "original"); f:close()
    os.remove(src); os.remove(Edit.backupPath(src))
end)

print(string.format("%d passed, %d failed", passed, failed))
os.exit(failed == 0 and 0 or 1)
