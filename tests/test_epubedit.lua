-- Run from the repo root:  luajit tests/test_epubedit.lua
package.path = "termreplace.koplugin/?.lua;" .. package.path

-- Fake ffi/archiver so readBook/writeBook can run without KOReader.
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
        self.extracted = (self.extracted or 0) + 1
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
local real_rename, real_remove = os.rename, os.remove
os.rename = function(a, b)
    if fake_archives[a] then
        fake_archives[b] = fake_archives[a]
        fake_archives[a] = nil
        return true
    end
    return real_rename(a, b)
end
os.remove = function(p)
    if fake_archives[p] then fake_archives[p] = nil return true end
    return real_remove(p)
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
local run = Edit.replaceAll

-- A small book: container + OPF with a spine order that differs from the archive order.
local OPF = [[<package><manifest>
  <item id="c2" href="Text/ch%202.xhtml" media-type="application/xhtml+xml"/>
  <item href="Text/ch1.xhtml" id="c1" media-type="application/xhtml+xml"/>
  <item id="ncx" href="toc.ncx"/>
</manifest><spine toc="ncx"><itemref idref="c1"/><itemref idref="c2"/></spine></package>]]
local function makeBook(path, ch1, ch2, toc)
    fake_archives[path] = {
        { path = "mimetype", content = "application/epub+zip" },
        { path = "META-INF/container.xml", content = [[<container><rootfiles><rootfile full-path="OEBPS/content.opf"/></rootfiles></container>]] },
        { path = "OEBPS/content.opf", content = OPF },
        { path = "OEBPS/Text/ch 2.xhtml", content = ch2 },
        { path = "OEBPS/Text/ch1.xhtml", content = ch1 },
        { path = "OEBPS/toc.ncx", content = toc or "<navPoint><text>Foo</text></navPoint>" },
        { path = "OEBPS/style.css", content = ".Foo{}" },
        { path = "OEBPS/img.jpg", content = "\0\1Foo" },
    }
end
local function entryContent(path, entry)
    for _, f in ipairs(fake_archives[path]) do
        if f.path == entry then return f.content end
    end
end

-- ---------------------------------------------------------------- matching

test("plain text replacement", function()
    local out, n = run("<p>Lin Feng met Lin Feng.</p>", { find = "Lin Feng", replace = "Lin Fan" })
    eq(out, "<p>Lin Fan met Lin Fan.</p>"); eq(n, 2)
end)

test("attributes and tag names untouched", function()
    local out, n = run([[<a title="Foo" href="Foo.xhtml">Foo</a>]], { find = "Foo", replace = "Bar" })
    eq(out, [[<a title="Foo" href="Foo.xhtml">Bar</a>]]); eq(n, 1)
end)

test("quoted > inside attribute", function()
    eq(run([[<img alt="a > Foo"/>Foo]], { find = "Foo", replace = "Bar" }), [[<img alt="a > Foo"/>Bar]])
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
    eq(run("<p>X</p>", { find = "X", replace = "100%1" }), "<p>100%1</p>")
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

test("replaceAt with a subset", function()
    local content = "<p>A x A y A</p>"
    local cm = Edit.compile{ find = "A", replace = "BB" }
    local matches = Edit.findIn(content, cm)
    eq(#matches, 3)
    local out, n, placed = Edit.replaceAt(content, matches, cm.repl, function(i) return i ~= 2 end)
    eq(out, "<p>BB x A y BB</p>"); eq(n, 2)
    eq(out:sub(placed[2].s, placed[2].e), "BB", "placed positions account for earlier growth")
end)

test("text entry detection", function()
    eq(Edit.isTextEntry("OEBPS/Text/ch1.xhtml"), true)
    eq(Edit.isTextEntry("ch1.HTML"), true)
    eq(Edit.isTextEntry("toc.ncx"), true)
    eq(Edit.isTextEntry("content.opf"), false)
    eq(Edit.isTextEntry("styles/Foo.css"), false)
end)

-- ---------------------------------------------------------------- helpers

test("entity decoding", function()
    eq(Edit.decodeEntities("Lin&#8217;s &amp; &#x4E00; &nbsp;&bogus;"), "Lin’s & 一  &bogus;")
end)

test("utf8 safe cuts", function()
    local s = "ab林枫cd"
    eq(Edit.utf8Head(s, 4), "ab")     -- would cut inside 林
    eq(Edit.utf8Head(s, 5), "ab林")
    eq(Edit.utf8Tail(s, 4), "cd")      -- would start inside 枫
    eq(Edit.utf8Tail(s, 5), "枫cd")
end)

test("snippet keeps the sentence and marks the term", function()
    local content = "<p>First sentence here. Then <i>Lin</i> said Foo would come! Next one.</p>"
    local segs = Edit.segments(content)
    local m = Edit.findIn(content, Edit.compile{ find = "Foo", replace = "x" }, segs)[1]
    eq(Edit.snippet(content, segs, m), "Then Lin said [Foo] would come!")
end)

test("snippet stops at paragraph boundaries and decodes entities", function()
    local content = "<p>Other paragraph</p><p>Tom &amp; Foo</p><p>Next paragraph</p>"
    local segs = Edit.segments(content)
    local m = Edit.findIn(content, Edit.compile{ find = "Foo", replace = "x" }, segs)[1]
    eq(Edit.snippet(content, segs, m), "Tom & [Foo]")
end)

test("long snippet is cut on a UTF-8 boundary", function()
    local long = string.rep("林", 60)
    local content = "<p>" .. long .. "Foo" .. long .. "</p>"
    local segs = Edit.segments(content)
    local m = Edit.findIn(content, Edit.compile{ find = "Foo", replace = "x" }, segs)[1]
    local s = Edit.snippet(content, segs, m, 30)
    eq(s, "…" .. string.rep("林", 10) .. "[Foo]" .. string.rep("林", 10) .. "…")
end)

test("spine order: relative, URL-encoded hrefs, attribute order", function()
    local order = Edit.spineOrder{
        ["META-INF/container.xml"] = [[<rootfile media-type="x" full-path="OEBPS/content.opf"/>]],
        ["OEBPS/content.opf"] = OPF,
    }
    eq(order["OEBPS/Text/ch1.xhtml"], 1)
    eq(order["OEBPS/Text/ch 2.xhtml"], 2)
    eq(order["OEBPS/toc.ncx"], nil)
    eq(Edit.spineOrder{}, nil, "missing OPF")
end)

-- ---------------------------------------------------------------- book flow

test("readBook: reading order, only text kept, progress per entry", function()
    makeBook("/b.epub", "<p>Foo one</p>", "<p>Foo two Foo</p>")
    local calls = {}
    local book = assert(Edit.readBook("/b.epub", function(done, total) calls[#calls + 1] = done .. "/" .. total end))
    eq(#calls, 8); eq(calls[1], "1/8"); eq(calls[8], "8/8")
    eq(book.entries[1].path, "OEBPS/Text/ch1.xhtml")
    eq(book.entries[2].path, "OEBPS/Text/ch 2.xhtml")
    eq(book.entries[3].path, "OEBPS/toc.ncx", "non-spine entries last")
    eq(book.by_path["OEBPS/style.css"], nil)
    eq(book.mimetype, "application/epub+zip")
end)

test("readBook can be stopped", function()
    makeBook("/b.epub", "<p>x</p>", "<p>y</p>")
    local book, err = Edit.readBook("/b.epub", function(done) return done < 3 end)
    eq(book, nil); eq(err, Edit.STOPPED)
end)

test("scan: order, keys, labels", function()
    makeBook("/b.epub", "<p>Foo one</p>", "<p>Foo two Foo</p>")
    local book = assert(Edit.readBook("/b.epub"))
    local occs = Edit.scan(book, { find = "Foo", replace = "Bar" }, { snippets = true })
    eq(#occs, 4)
    eq(occs[1].key, "1:1"); eq(occs[2].key, "2:1"); eq(occs[3].key, "2:2"); eq(occs[4].key, "3:1")
    eq(occs[1].text, "[Foo] one")
    eq(occs[1].label, "12%") -- byte 4 of 34 bytes of spine text
    assert(occs[3].label ~= nil and occs[4].label == nil, "toc has no position label")
end)

test("apply all + write: mimetype first and stored, other files copied", function()
    makeBook("/b.epub", "<p>Foo one</p>", "<p>Foo two Foo</p>")
    local book = assert(Edit.readBook("/b.epub"))
    local n = Edit.applyRule(book, { find = "Foo", replace = "Bar" })
    eq(n, 4)
    local calls = 0
    assert(Edit.writeBook(book, "/b.epub", function() calls = calls + 1 end))
    eq(calls, 8)
    local out = fake_archives["/b.epub"]
    eq(out[1].path, "mimetype"); eq(out.comp["mimetype"], "store")
    eq(out.comp["OEBPS/Text/ch1.xhtml"], "deflate")
    eq(#out, 8)
    eq(entryContent("/b.epub", "OEBPS/Text/ch1.xhtml"), "<p>Bar one</p>")
    eq(entryContent("/b.epub", "OEBPS/Text/ch 2.xhtml"), "<p>Bar two Bar</p>")
    eq(entryContent("/b.epub", "OEBPS/toc.ncx"), "<navPoint><text>Bar</text></navPoint>")
    eq(entryContent("/b.epub", "OEBPS/style.css"), ".Foo{}")
    eq(entryContent("/b.epub", "OEBPS/img.jpg"), "\0\1Foo")
end)

test("apply a selection only", function()
    makeBook("/b.epub", "<p>Foo one</p>", "<p>Foo two Foo</p>")
    local book = assert(Edit.readBook("/b.epub"))
    local n = Edit.applyRule(book, { find = "Foo", replace = "Bar" }, { ["2:2"] = true, ["1:1"] = true })
    eq(n, 2)
    eq(book.entries[1].content, "<p>Bar one</p>")
    eq(book.entries[2].content, "<p>Foo two Bar</p>")
    eq(book.entries[3].content, "<navPoint><text>Foo</text></navPoint>")
end)

test("stopping the write leaves the original untouched", function()
    makeBook("/b.epub", "<p>Foo</p>", "<p>x</p>")
    local book = assert(Edit.readBook("/b.epub"))
    Edit.applyRule(book, { find = "Foo", replace = "Bar" })
    local ok, err = Edit.writeBook(book, "/b.epub", function(done) return done < 5 end)
    eq(ok, nil); eq(err, Edit.STOPPED)
    eq(fake_archives["/b.epub.termreplace-tmp"], nil, "temp file removed")
    eq(entryContent("/b.epub", "OEBPS/Text/ch1.xhtml"), "<p>Foo</p>")
end)

-- ---------------------------------------------------------------- undo

local RULE = { find = "Foo", replace = "Lin" }

test("undo changes back only the places that were changed", function()
    -- "Lin" already exists in the book before the replacement
    makeBook("/u.epub", "<p>Lin and Foo met.</p>", "<p>Foo saw Lin.</p>", "<text>Chapter</text>")
    local book = assert(Edit.readBook("/u.epub"))
    local n, batch = Edit.applyRule(book, RULE)
    eq(n, 2); eq(#batch.recs, 2)
    eq(book.entries[1].content, "<p>Lin and Lin met.</p>")
    local keys, matched, unmatched = Edit.matchRecords(book, RULE, { batch })
    eq(matched, 2); eq(unmatched, 0)
    eq(Edit.applyRule(book, Edit.reverse(RULE), keys), 2)
    eq(book.entries[1].content, "<p>Lin and Foo met.</p>")
    eq(book.entries[2].content, "<p>Foo saw Lin.</p>")
end)

test("undo falls back to position when the text around changed", function()
    makeBook("/u.epub", "<p>Lin and Foo met.</p>", "<p>x</p>", "<text>Chapter</text>")
    local book = assert(Edit.readBook("/u.epub"))
    local _, batch = Edit.applyRule(book, RULE)
    -- a later edit changes the words right after the replaced name
    Edit.applyRule(book, { find = "met", replace = "talked" })
    local keys, matched, unmatched = Edit.matchRecords(book, RULE, { batch })
    eq(matched, 1); eq(unmatched, 0)
    Edit.applyRule(book, Edit.reverse(RULE), keys)
    eq(book.entries[1].content, "<p>Lin and Foo talked.</p>")
end)

test("undo reports places it can't find safely", function()
    makeBook("/u.epub", "<p>Lin and Foo met.</p>", "<p>x</p>", "<text>Chapter</text>")
    local book = assert(Edit.readBook("/u.epub"))
    local _, batch = Edit.applyRule(book, RULE)
    -- context changed AND the number of "Lin" in the chapter changed
    Edit.applyRule(book, { find = "met", replace = "met Lin" })
    local keys, matched, unmatched = Edit.matchRecords(book, RULE, { batch })
    eq(matched, 0); eq(unmatched, 1)
    eq(next(keys), nil)
end)

test("undo after a partial replacement keeps untouched places", function()
    makeBook("/u.epub", "<p>Foo. Foo. Foo.</p>", "<p>x</p>", "<text>Chapter</text>")
    local book = assert(Edit.readBook("/u.epub"))
    local _, batch = Edit.applyRule(book, RULE, { ["1:2"] = true })
    eq(book.entries[1].content, "<p>Foo. Lin. Foo.</p>")
    local keys, matched = Edit.matchRecords(book, RULE, { batch })
    eq(matched, 1)
    Edit.applyRule(book, Edit.reverse(RULE), keys)
    eq(book.entries[1].content, "<p>Foo. Foo. Foo.</p>")
end)

-- ---------------------------------------------------------------- files

test("copyFile and backupOnce", function()
    local base = os.tmpname()
    real_remove(base)
    local src = base .. "-book.epub"
    local f = assert(io.open(src, "wb")); f:write("original"); f:close()
    assert(Edit.backupOnce(src))
    f = assert(io.open(src, "wb")); f:write("edited"); f:close()
    assert(Edit.backupOnce(src)) -- must not overwrite the first backup
    f = assert(io.open(Edit.backupPath(src), "rb")); eq(f:read("*a"), "original"); f:close()
    real_remove(src); real_remove(Edit.backupPath(src))
end)

print(string.format("%d passed, %d failed", passed, failed))
os.exit(failed == 0 and 0 or 1)
