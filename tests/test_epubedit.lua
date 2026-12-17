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
                return { path = f.path, mode = f.mode or "file", size = #f.content, index = i }
            end
        end
    end
    function Reader:extractToMemory(index)
        return self.files[index].content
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
    local matches = Edit.findIn(content, Edit.compile{ find = "A" })
    eq(#matches, 3)
    local out, n, placed, kept = Edit.replaceAt(content, matches, function(i) return i ~= 2 and "BB" or nil end)
    eq(out, "<p>BB x A y BB</p>"); eq(n, 2)
    eq(out:sub(placed[2].s, placed[2].e), "BB", "placed positions account for earlier growth")
    eq(out:sub(kept[2], kept[2]), "A", "kept positions too")
end)

test("spaces match line breaks in the source", function()
    local out, n = run("<p>Lin\n  Feng and Lin Feng</p>", { find = "Lin Feng", replace = "X" })
    eq(out, "<p>X and X</p>"); eq(n, 2)
    local _, n2 = run("<p>LIN\nfeng</p>", { find = "Lin Feng", replace = "X", case_sensitive = false })
    eq(n2, 1)
end)

test("a new term containing the old one is not applied twice", function()
    local rule = { find = "Lin", replace = "Lin Feng" }
    local out, n = run("<p>Lin met Lin Feng and Lin</p>", rule)
    eq(out, "<p>Lin Feng met Lin Feng and Lin Feng</p>"); eq(n, 2)
    local _, again = run(out, rule)
    eq(again, 0)
end)

test("case-only changes", function()
    local out, n = run("<p>sect SECT Sect</p>", { find = "sect", replace = "Sect", case_sensitive = false })
    eq(out, "<p>Sect Sect Sect</p>"); eq(n, 2)
end)

local function wild(src, find)
    return run(src, { find = find, replace = "", wildcard = true })
end

test("wildcard in the middle", function()
    local out, n = wild("<p>End. visit ⓐⓑ★novel.c૦m for the latest chapter</p><p>visit a(b)c.com for the latest chapter!</p>",
        "visit * for the latest chapter")
    eq(out, "<p>End. </p><p>!</p>"); eq(n, 2)
end)

test("wildcard at the edges takes one run without spaces", function()
    eq(wild("<p>updated by freew(e)bnovel.(c)om He left.</p>", "updated by *"), "<p> He left.</p>")
    eq(wild("<p>Go to novel·fire·net for more</p>", "* for more"), "<p>Go to </p>")
    local _, n = wild("<p>updated by</p>", "updated by *")
    eq(n, 0, "needs something to match")
end)

test("wildcard limits: length and tags", function()
    local long = string.rep("word ", 30)
    local _, n = wild("<p>visit " .. long .. "for more</p>", "visit * for more")
    eq(n, 0)
    local out, n2 = wild("<p>visit " .. long .. "visit x.com for more</p>", "visit * for more")
    eq(n2, 1); eq(out, "<p>visit " .. long .. "</p>", "a nearer start still matches")
    local _, n3 = wild("<p>visit <a>x.com</a> for more</p>", "visit * for more")
    eq(n3, 0)
    local _, n4 = wild("<p>visit " .. string.rep("林", 60) .. " for more</p>", "visit * for more")
    eq(n4, 1, "characters are counted, not bytes")
end)

test("only * finds nothing, * is literal without the option", function()
    eq(Edit.compile{ find = " * ", wildcard = true }, nil)
    local out = run("<p>a*b axb</p>", { find = "a*b", replace = "c" })
    eq(out, "<p>c axb</p>")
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

local CH1, CH2, TOC = "OEBPS/Text/ch1.xhtml", "OEBPS/Text/ch 2.xhtml", "OEBPS/toc.ncx"
local PLAIN_TOC = "<text>Chapter</text>"

local function openBook(...)
    makeBook("/b.epub", ...)
    return assert(Edit.inspect("/b.epub"))
end
local function text(path) return entryContent("/b.epub", path) end
local function apply(book, change, ...)
    local counts, batches = Edit.apply(book, { change }, true, ...)
    assert(counts, batches)
    return counts[1], batches[1]
end

test("inspect: reading order and file count", function()
    local book = openBook("<p>a</p>", "<p>b</p>")
    eq(book.order[CH1], 1); eq(book.order[CH2], 2); eq(book.order[TOC], 3)
    eq(book.count, 8); eq(book.mimetype, "application/epub+zip")
end)

test("scan: order, keys, labels, existing, progress", function()
    local calls = {}
    local res = assert(Edit.scan(openBook("<p>Foo one Bar</p>", "<p>Foo two Foo</p>"),
        { find = "Foo", replace = "Bar" }, { list = true },
        function(done, total) calls[#calls + 1] = done .. "/" .. total end))
    eq(res.total, 4); eq(res.existing, 1)
    eq(res.occs[1].key, CH1 .. ":1"); eq(res.occs[3].key, CH2 .. ":2"); eq(res.occs[4].key, TOC .. ":1")
    eq(res.occs[1].text, "[Foo] one Bar")
    assert(res.occs[3].label ~= nil and res.occs[4].label == nil, "toc has no position label")
    eq(#calls, 8); eq(calls[8], "8/8")
end)

test("scan: limit and stop", function()
    local book = openBook("<p>Foo</p>", "<p>Foo Foo</p>")
    local res = assert(Edit.scan(book, { find = "Foo", replace = "Bar" }, { list = true, limit = 3 }))
    eq(res.too_many, true); eq(res.occs, nil); eq(res.total, 4, "still counts everything")
    local none, err = Edit.scan(book, { find = "Foo", replace = "Bar" }, {}, function(done) return done < 3 end)
    eq(none, nil); eq(err, Edit.STOPPED)
end)

test("scan: variants grouped by text", function()
    local res = assert(Edit.scan(openBook("<p>visit a.com now</p><p>visit b.com now</p>", "<p>visit b.com now</p>"),
        { find = "visit * now", replace = "", wildcard = true }, { variants = true }))
    eq(#res.variants, 2)
    eq(res.variants[1].text, "visit b.com now"); eq(res.variants[1].count, 2)
end)

test("apply all: mimetype first, media stored, other files copied", function()
    local n, batch = apply(openBook("<p>Foo one</p>", "<p>Foo two Foo</p>"), { rule = { find = "Foo", replace = "Bar" } })
    eq(n, 4)
    local out = fake_archives["/b.epub"]
    eq(out[1].path, "mimetype"); eq(out.comp["mimetype"], "store")
    eq(out.comp[CH1], "deflate"); eq(out.comp["OEBPS/img.jpg"], "store"); eq(#out, 8)
    eq(text(CH1), "<p>Bar one</p>"); eq(text(CH2), "<p>Bar two Bar</p>")
    eq(text(TOC), "<navPoint><text>Bar</text></navPoint>")
    eq(text("OEBPS/style.css"), ".Foo{}"); eq(text("OEBPS/img.jpg"), "\0\1Foo")
    eq(#batch.recs, 0, "compact history"); eq(batch.all[CH2], 2)
end)

test("apply a selection, by key and by text", function()
    local n = apply(openBook("<p>Foo one</p>", "<p>Foo two Foo</p>"),
        { rule = { find = "Foo", replace = "Bar" }, keys = { [CH2 .. ":2"] = true } })
    eq(n, 1); eq(text(CH1), "<p>Foo one</p>"); eq(text(CH2), "<p>Foo two Bar</p>")
    n = apply(openBook("<p>by a.com</p>", "<p>by hand</p>"),
        { rule = { find = "by *", replace = "", wildcard = true }, texts = { ["by a.com"] = true } })
    eq(n, 1); eq(text(CH1), "<p></p>"); eq(text(CH2), "<p>by hand</p>")
end)

test("counting several rules doesn't write", function()
    local book = openBook("<p>A B</p>", "<p>x</p>")
    local counts = assert(Edit.apply(book, { { rule = { find = "A", replace = "B" } }, { rule = { find = "B", replace = "C" } } }, false))
    eq(counts[1], 1); eq(counts[2], 2); eq(text(CH1), "<p>A B</p>")
end)

test("stopping the write leaves the original untouched", function()
    local book = openBook("<p>Foo</p>", "<p>x</p>")
    local counts, err = Edit.apply(book, { { rule = { find = "Foo", replace = "Bar" } } }, true, function(done) return done < 5 end)
    eq(counts, nil); eq(err, Edit.STOPPED)
    eq(fake_archives["/b.epub.termreplace-tmp"], nil, "temp file removed")
    eq(text(CH1), "<p>Foo</p>")
end)

-- ---------------------------------------------------------------- undo

local RULE = { find = "Foo", replace = "Lin" }

local function changeBack(book, rule, batches, keys, new_term)
    local found = assert(Edit.findPlaces(book, rule, batches))
    local n, left, switched = Edit.changePlaces(book, rule, found, keys, new_term)
    assert(n, left)
    return n, found, left, switched
end

test("undo changes back only the places that were changed", function()
    local c1, c2 = "<p>Lin and Foo met.</p>", "<p>Foo saw Foo.</p>"
    local book = openBook(c1, c2, PLAIN_TOC)
    local _, batch = apply(book, { rule = RULE })
    eq(#batch.recs, 1, "mixed chapter is detailed"); eq(batch.all[CH2], 2)
    local n, found, left = changeBack(book, RULE, { batch })
    eq(n, 3); eq(found.unmatched, 0); eq(found.total, 4)
    eq(Edit.batchIsEmpty(left), true)
    eq(text(CH1), c1); eq(text(CH2), c2)
end)

test("undo falls back to position when the text around changed", function()
    local book = openBook("<p>Lin and Foo met.</p>", "<p>x</p>", PLAIN_TOC)
    local _, batch = apply(book, { rule = RULE })
    apply(book, { rule = { find = "met", replace = "talked" } })
    changeBack(book, RULE, { batch })
    eq(text(CH1), "<p>Lin and Foo talked.</p>")
end)

test("undo reports places it can't find safely", function()
    local book = openBook("<p>Lin and Foo met.</p>", "<p>Foo met</p>", PLAIN_TOC)
    local _, batch = apply(book, { rule = RULE })
    apply(book, { rule = { find = "met", replace = "met Lin" } })
    local found = assert(Edit.findPlaces(book, RULE, { batch }))
    eq(found.matched, 0); eq(found.unmatched, 2)
    eq(found.lost.all[CH2], 1); eq(#found.lost.recs, 1)
end)

test("partial change back keeps the rest undoable", function()
    local c = "<p>Foo. Foo. Foo.</p>"
    local book = openBook(c, "<p>x</p>", PLAIN_TOC)
    local _, batch = apply(book, { rule = RULE })
    local n, _, left = changeBack(book, RULE, { batch }, { [CH1 .. ":2"] = true })
    eq(n, 1); eq(text(CH1), "<p>Lin. Foo. Lin.</p>"); eq(#left.recs, 2)
    n = changeBack(book, RULE, { left })
    eq(n, 2); eq(text(CH1), c)
end)

test("undo restores the original capitals and line breaks", function()
    local c = "<p>azure sect, AZURE\nSECT, Azure Sect</p>"
    local rule = { find = "Azure Sect", replace = "Clan", case_sensitive = false }
    local book = openBook(c, "<p>x</p>", PLAIN_TOC)
    local _, batch = apply(book, { rule = rule })
    eq(text(CH1), "<p>Clan, Clan, Clan</p>")
    changeBack(book, rule, { batch })
    eq(text(CH1), c)
end)

test("undo when the old term contains the new one", function()
    local c = "<p>Lin Feng Feng, Lin Feng and Lin</p>"
    local rule = { find = "Lin Feng", replace = "Lin" }
    local book = openBook(c, "<p>x</p>", PLAIN_TOC)
    local n, batch = apply(book, { rule = rule })
    eq(n, 2)
    local n2 = changeBack(book, rule, { batch })
    eq(n2, 2); eq(text(CH1), c)
end)

test("switching some places to another term splits the history", function()
    local c = "<p>foo. Foo. Foo.</p>"
    local rule = { find = "Foo", replace = "Lin", case_sensitive = false }
    local book = openBook(c, "<p>x</p>", PLAIN_TOC)
    local _, batch = apply(book, { rule = rule })
    local n, _, left, switched = changeBack(book, rule, { batch }, { [CH1 .. ":1"] = true }, "Fan")
    eq(n, 1); eq(text(CH1), "<p>Fan. Lin. Lin.</p>")
    changeBack(book, { find = "Foo", replace = "Fan", case_sensitive = false }, { switched })
    changeBack(book, rule, { left })
    eq(text(CH1), c)
end)

test("removals can be changed back", function()
    local c1 = "<p>He left!visit a.com now</p><p>visit b(c).com now</p><p>visit b(c).com now</p>"
    local c2 = "<p>visit d.com nowvisit e.com now</p>"
    local rule = { find = "visit * now", replace = "", wildcard = true, whole_word = false }
    local book = openBook(c1, c2, PLAIN_TOC)
    local n, batch = apply(book, { rule = rule })
    eq(n, 5); eq(text(CH1), "<p>He left!</p><p></p><p></p>"); eq(text(CH2), "<p></p>")
    local n2, found = changeBack(book, rule, { batch })
    eq(n2, 5); eq(found.unmatched, 0)
    eq(text(CH1), c1); eq(text(CH2), c2)
end)

test("wildcard replacement restores each original", function()
    local c = "<p>by a.com and by b.com</p>"
    local rule = { find = "by *", replace = "X", wildcard = true }
    local book = openBook(c, "<p>x</p>", PLAIN_TOC)
    local _, batch = apply(book, { rule = rule })
    eq(text(CH1), "<p>X and X</p>")
    changeBack(book, rule, { batch })
    eq(text(CH1), c)
end)

test("history from v0.2.0 still works", function()
    local book = openBook("<p>Lin and Lin met.</p>", "<p>x</p>", PLAIN_TOC)
    local old = { counts = { [CH1] = 2 }, recs = { { p = CH1, i = 2, b = "<p>Lin and ", a = " met.</p>" } } }
    local n = changeBack(book, RULE, { old })
    eq(n, 1); eq(text(CH1), "<p>Lin and Foo met.</p>")
end)

test("re-applying to a fresh copy replaces stale history", function()
    local book = openBook("<p>Foo Foo</p>", "<p>x</p>", PLAIN_TOC)
    local _, first = apply(book, { rule = RULE })
    book = openBook("<p>Foo Foo</p>", "<p>x</p>", PLAIN_TOC)
    local _, second = apply(book, { rule = RULE })
    local merged = Edit.mergeHistory({ first }, second)
    eq(#merged, 1)
    local n, found = changeBack(book, RULE, merged)
    eq(n, 2); eq(found.unmatched, 0)
end)

test("places in chapters that are gone are reported", function()
    local book = openBook("<p>x</p>", "<p>x</p>", PLAIN_TOC)
    local found = assert(Edit.findPlaces(book, RULE, { { all = { gone = 4 }, counts = {}, recs = {} } }))
    eq(found.unmatched, 4)
end)

-- ---------------------------------------------------------------- files

test("copyFile and backupOnce", function()
    local base = os.tmpname()
    real_remove(base)
    local src = base .. "-book.epub"
    local f = assert(io.open(src, "wb")); f:write("original"); f:close()
    local ok, made = Edit.backupOnce(src)
    eq(ok, true); eq(made, true)
    f = assert(io.open(src, "wb")); f:write("edited"); f:close()
    ok, made = Edit.backupOnce(src)
    eq(ok, true); eq(made, false) -- must not overwrite the first backup
    f = assert(io.open(Edit.backupPath(src), "rb")); eq(f:read("*a"), "original"); f:close()
    real_remove(src); real_remove(Edit.backupPath(src))
end)

print(string.format("%d passed, %d failed", passed, failed))
os.exit(failed == 0 and 0 or 1)
