--[[--
Term replacement inside EPUB files.

The book is never held in memory: every operation reads one chapter at a time
(novels with 7000+ chapters and 100 MB of text have to work on a Kindle).
Archive access uses KOReader's ffi/archiver (libarchive), required only when
needed; tests/test_epubedit.lua replaces it with a fake.

Vocabulary:
* rule        - { find, replace, whole_word, case_sensitive, wildcard }
* occurrence  - one place where a term appears, identified by "path:n"
                (n = index of the match in that chapter)
* batch       - what is needed to find the changed places again (undo):
                  all    = { [path] = n }  every occurrence of the new term in
                           that chapter (n of them) came from this change
                  recs   = { record }      places in the other chapters
                  counts = { [path] = occurrences of the new term afterwards }
* record      - { p = path, i = index among the new term's matches, b, a = text
                  around it, o = original text when it differs from rule.find,
                  s = byte position (removals only) }

@module termreplace_epubedit
]]

local M = {}

M.STOPPED = "stopped"
M.CONTEXT_BYTES = 24
M.REMOVAL_CONTEXT_BYTES = 40
M.SNIPPET_BYTES = 90
M.WILDCARD_CHARS = 60 -- longest text a * may stand for

-- ---------------------------------------------------------------------------
-- Text helpers
-- ---------------------------------------------------------------------------

local function patternEscape(s)
    return (s:gsub("[%^%$%(%)%%%.%[%]%*%+%-%?]", "%%%0"))
end

local function xmlEscape(s)
    return (s:gsub("&", "&amp;"):gsub("<", "&lt;"):gsub(">", "&gt;"))
end
M.xmlEscape = xmlEscape

local function isWordChar(c)
    return c ~= "" and c:match("[%w_]") ~= nil
end

local function utf8char(cp)
    if cp < 0x80 then return string.char(cp) end
    if cp < 0x800 then
        return string.char(0xC0 + math.floor(cp / 0x40), 0x80 + cp % 0x40)
    end
    if cp < 0x10000 then
        return string.char(0xE0 + math.floor(cp / 0x1000), 0x80 + math.floor(cp / 0x40) % 0x40, 0x80 + cp % 0x40)
    end
    return string.char(0xF0 + math.floor(cp / 0x40000), 0x80 + math.floor(cp / 0x1000) % 0x40,
        0x80 + math.floor(cp / 0x40) % 0x40, 0x80 + cp % 0x40)
end

local NAMED_ENTITIES = {
    amp = "&", lt = "<", gt = ">", quot = '"', apos = "'", nbsp = " ",
    mdash = "—", ndash = "–", hellip = "…", lsquo = "‘", rsquo = "’", ldquo = "“", rdquo = "”",
}

--- Decodes character references, for display only.
function M.decodeEntities(s)
    return (s:gsub("&(#?)([xX]?)(%w+);", function(hash, x, v)
        if hash == "#" then
            local cp = tonumber(v, x ~= "" and 16 or 10)
            if cp and cp > 0 and cp < 0x110000 then return utf8char(cp) end
            return nil
        end
        return NAMED_ENTITIES[x .. v]
    end))
end

local function isContinuation(b)
    return b ~= nil and b >= 0x80 and b < 0xC0
end

--- First n bytes of s, never cutting a UTF-8 character.
function M.utf8Head(s, n)
    if #s <= n then return s end
    while n > 0 and isContinuation(s:byte(n + 1)) do n = n - 1 end
    return s:sub(1, n)
end

--- Last n bytes of s, never cutting a UTF-8 character.
function M.utf8Tail(s, n)
    if #s <= n then return s end
    local start = #s - n + 1
    while start <= #s and isContinuation(s:byte(start)) do start = start + 1 end
    return s:sub(start)
end

-- ---------------------------------------------------------------------------
-- Matching
-- ---------------------------------------------------------------------------

local function charCount(s)
    local _s, n = s:gsub("[^\128-\191]", "")
    return n
end

local function shortEnough(s)
    return #s <= M.WILDCARD_CHARS or charCount(s) <= M.WILDCARD_CHARS
end

-- Finder for terms with wildcards. pats are the literal pieces between the *s.
-- A * between pieces is the shortest text of at most WILDCARD_CHARS characters;
-- a * at the start or end is one run of non-space characters.
local function wildcardFinder(pats, lead, trail)
    return function(text, init)
        local from = init
        while true do
            local s, e = text:find(pats[1], from)
            if not s then return nil end
            from = s + 1
            local ok = true
            for i = 2, #pats do
                local s2, e2 = text:find(pats[i], e + 1)
                if not s2 then return nil end
                if not shortEnough(text:sub(e + 1, s2 - 1)) then
                    ok = false
                    break
                end
                e = e2
            end
            if ok and trail then
                local run = text:match("^%S+", e + 1)
                ok = run ~= nil and shortEnough(run)
                if ok then e = e + #run end
            end
            if ok and lead then
                local start = s
                while start > init and not text:sub(start - 1, start - 1):find("%s") do
                    start = start - 1
                end
                ok = start < s and shortEnough(text:sub(start, s - 1))
                if ok then s = start end
            end
            if ok then return s, e end
        end
    end
end

--- Compiles a rule, or returns nil when there is nothing to search for.
-- whole_word only applies at edges that are ASCII letters/digits/underscore, so CJK
-- terms and terms ending in punctuation ("Mr.") still match. Spaces in the term
-- match any whitespace, because the book's source may wrap lines there.
-- rule.raw: find every occurrence, even inside an existing new term.
function M.compile(rule)
    local find = rule.find or ""
    if not find:find("%S") then return nil end
    local pieces, lead, trail = { find }, false, false
    local wildcard = rule.wildcard and find:find("*", 1, true) ~= nil
    if wildcard then
        pieces = {}
        for p in find:gmatch("[^*]+") do pieces[#pieces + 1] = p end
        if not table.concat(pieces):find("%S") then return nil end
        lead, trail = find:sub(1, 1) == "*", find:sub(-1) == "*"
    end
    local pats, needle = {}, nil
    for i, p in ipairs(pieces) do
        local escaped = xmlEscape(p)
        local pat = patternEscape(escaped)
        if rule.case_sensitive == false then
            -- only ASCII letters are folded; patternEscape never puts a letter after %
            pat = pat:gsub("%a", function(c) return "[" .. c:lower() .. c:upper() .. "]" end)
        else
            for word in escaped:gmatch("%S+") do
                if not needle or #word > #needle then needle = word end
            end
        end
        pat = pat:gsub("%s+", "%%s+")
        if rule.whole_word ~= false then
            if i == 1 and not lead and isWordChar(p:sub(1, 1)) then pat = "%f[%w_]" .. pat end
            if i == #pieces and not trail and isWordChar(p:sub(-1)) then pat = pat .. "%f[^%w_]" end
        end
        pats[i] = pat
    end
    local cm = {
        repl = xmlEscape(rule.replace or ""),
        needle = needle, -- plain text every match contains (nil when folding case)
        pat = pats[1],
        wildcard = wildcard,
    }
    if wildcard then
        cm.find = wildcardFinder(pats, lead, trail)
    else
        local pat = pats[1]
        cm.find = function(text, init) return text:find(pat, init) end
        if not rule.raw and cm.repl ~= "" and cm.repl:find(pat) then
            -- "Lin" -> "Lin Feng": leave the "Lin" of an existing "Lin Feng" alone
            cm.guard = M.compile{ find = rule.replace, whole_word = rule.whole_word, raw = true }
        end
    end
    return cm
end

--- The rule that finds every occurrence of rule's new term.
function M.reverse(rule)
    return {
        find = rule.replace, replace = rule.find, raw = true,
        whole_word = rule.whole_word, case_sensitive = rule.case_sensitive,
    }
end

local BLOCK_TAGS = {}
for _, t in ipairs{ "p", "div", "br", "li", "ul", "ol", "dd", "dt", "dl", "h1", "h2", "h3", "h4", "h5", "h6",
        "blockquote", "section", "article", "aside", "header", "footer", "table", "tr", "td", "th",
        "title", "body", "head", "pre", "hr", "figure", "figcaption", "navpoint", "text" } do
    BLOCK_TAGS[t] = true
end

-- Returns the index of the ">" closing the tag that starts at i ("<"),
-- skipping quoted attribute values. Returns #s if unterminated.
local function findTagEnd(s, i)
    local j = i + 1
    while true do
        local k = s:find("[\"'>]", j)
        if not k then return #s end
        local ch = s:sub(k, k)
        if ch == ">" then return k end
        local q = s:find(ch, k + 1, true)
        if not q then return #s end
        j = q + 1
    end
end

--- Splits (X)HTML/XML into segments: { s, e, text = true } for character data,
--- { s, e, tag = "p" } for tags, { s, e } for anything else (comments, CDATA,
--- script and style bodies). Only text segments are ever searched or changed.
function M.segments(content)
    local segs = {}
    local pos, len = 1, #content
    while pos <= len do
        local lt = content:find("<", pos, true)
        local text_end = (lt or len + 1) - 1
        if text_end >= pos then
            segs[#segs + 1] = { s = pos, e = text_end, text = true }
        end
        if not lt then break end
        local close, tag
        if content:sub(lt, lt + 3) == "<!--" then
            local _, e = content:find("-->", lt + 4, true)
            close = e
        elseif content:sub(lt, lt + 8) == "<![CDATA[" then
            local _, e = content:find("]]>", lt + 9, true)
            close = e
        else
            close = findTagEnd(content, lt)
            tag = content:match("^</?%s*([%w:]+)", lt)
            tag = tag and tag:lower():gsub("^.*:", "")
            if (tag == "script" or tag == "style") and content:sub(lt + 1, lt + 1) ~= "/"
                    and content:sub(close - 1, close - 1) ~= "/" then
                local s = content:find("</%s*" .. tag .. "%s*>", close + 1)
                    or content:lower():find("</%s*" .. tag .. "%s*>", close + 1)
                if s then
                    -- the opening tag plus the body form one untouchable segment
                    segs[#segs + 1] = { s = lt, e = s - 1 }
                    pos = s
                    goto continue
                end
            end
        end
        close = close or len
        segs[#segs + 1] = { s = lt, e = close, tag = tag }
        pos = close + 1
        ::continue::
    end
    return segs
end

--- All matches of a compiled rule in the text of content, in order.
-- @treturn table { { s, e, seg } }
-- @treturn table segments (nil when the chapter was skipped without a match)
function M.findIn(content, cm, segs)
    local res = {}
    if not cm then return res, segs end
    -- cheap check first: most chapters don't contain most terms
    if cm.needle then
        if not content:find(cm.needle, 1, true) then return res, segs end
    elseif not content:find(cm.pat) then
        return res, segs
    end
    segs = segs or M.segments(content)
    for si, seg in ipairs(segs) do
        if seg.text then
            local text = content:sub(seg.s, seg.e)
            local init = 1
            local gs, ge -- current occurrence of the new term (cm.guard)
            if cm.guard then gs, ge = cm.guard.find(text, 1) end
            while init <= #text do
                local s, e = cm.find(text, init)
                if not s then break end
                if e < s then
                    init = s + 1
                else
                    while gs and ge < s do gs, ge = cm.guard.find(text, ge + 1) end
                    if not (gs and gs <= s and e <= ge) then
                        res[#res + 1] = { s = seg.s + s - 1, e = seg.s + e - 1, seg = si }
                    end
                    init = e + 1
                end
            end
        end
    end
    return res, segs
end

--- Replaces matches. want(i, match) returns the new (escaped) text, or nil to
--- leave that match alone.
-- @treturn string new content
-- @treturn int number of replacements
-- @treturn table { { s, e, i } } byte range of each inserted text in the new content
-- @treturn table { [i] = s } new start of each match that was left alone
function M.replaceAt(content, matches, want)
    local out, placed, kept = {}, {}, {}
    local pos, delta = 1, 0
    for i, m in ipairs(matches) do
        local repl = want(i, m)
        if repl then
            out[#out + 1] = content:sub(pos, m.s - 1)
            out[#out + 1] = repl
            local ns = m.s + delta
            placed[#placed + 1] = { s = ns, e = ns + #repl - 1, i = i }
            delta = delta + #repl - (m.e - m.s + 1)
            pos = m.e + 1
        else
            kept[i] = m.s + delta
        end
    end
    if #placed == 0 then return content, 0, placed, kept end
    out[#out + 1] = content:sub(pos)
    return table.concat(out), #placed, placed, kept
end

--- Replaces every match of rule in the text of content.
function M.replaceAll(content, rule)
    local cm = M.compile(rule)
    local matches = M.findIn(content, cm)
    local new, n = M.replaceAt(content, matches, function() return cm.repl end)
    return new, n
end

local function contextAt(content, s, e, c)
    c = c or M.CONTEXT_BYTES
    return content:sub(math.max(1, s - c), s - 1), content:sub(e + 1, e + c)
end

--- True for archive entries whose text should be searched and rewritten.
function M.isTextEntry(path)
    local p = path:lower()
    return p:match("%.x?html?$") ~= nil or p:match("%.ncx$") ~= nil
end

-- ---------------------------------------------------------------------------
-- Reading order (OPF spine)
-- ---------------------------------------------------------------------------

local function attr(tag, name)
    return tag:match("%s" .. name .. "%s*=%s*\"([^\"]*)\"") or tag:match("%s" .. name .. "%s*=%s*'([^']*)'")
end

local function urlDecode(s)
    return (s:gsub("%%(%x%x)", function(h) return string.char(tonumber(h, 16)) end))
end

local function joinPath(dir, href)
    href = href:gsub("#.*$", "")
    local parts = {}
    for p in (dir .. urlDecode(href)):gmatch("[^/]+") do
        if p == ".." then
            table.remove(parts)
        elseif p ~= "." then
            parts[#parts + 1] = p
        end
    end
    return table.concat(parts, "/")
end

--- Reading position of each spine document, from container.xml and the OPF.
-- @tparam table files path -> content (needs META-INF/container.xml and the OPF)
-- @treturn table|nil path -> spine index
function M.spineOrder(files)
    local container = files["META-INF/container.xml"]
    local opf_path = container and (attr(container:match("<[%w:]*rootfile%s[^>]*>") or "", "full%-path"))
    local opf = opf_path and files[opf_path]
    if not opf then return nil end
    local dir = opf_path:match("^(.*/)") or ""
    local hrefs = {}
    for tag in opf:gmatch("<[%w:]*item%s[^>]*>") do
        local id, href = attr(tag, "id"), attr(tag, "href")
        if id and href then hrefs[id] = joinPath(dir, href) end
    end
    local order, n = {}, 0
    for tag in opf:gmatch("<[%w:]*itemref%s[^>]*>") do
        local path = hrefs[attr(tag, "idref") or ""]
        if path and not order[path] then
            n = n + 1
            order[path] = n
        end
    end
    if n == 0 then return nil end
    return order
end

-- ---------------------------------------------------------------------------
-- Snippets
-- ---------------------------------------------------------------------------

local function lastSentenceEnd(s)
    local best
    local init = 1
    while true do
        local _, e = s:find("[%.!%?][\"'”’»)]*%s", init)
        if not e then break end
        best, init = e + 1, e + 1
    end
    for _, t in ipairs{ "。", "！", "？", "…」", "」" } do
        local i = 1
        while true do
            local _, e = s:find(t, i, true)
            if not e then break end
            if not best or e + 1 > best then best = e + 1 end
            i = e + 1
        end
    end
    return best
end

local function firstSentenceEnd(s)
    local _, e = s:find("[%.!%?][\"'”’»)]*", 1)
    local best = e
    for _, t in ipairs{ "。", "！", "？" } do
        local _, e2 = s:find(t, 1, true)
        if e2 and (not best or e2 < best) then best = e2 end
    end
    return best
end

local function squash(s)
    return (M.decodeEntities(s):gsub("%s+", " "))
end

--- The sentence around a match, as plain text, with the match in [brackets].
function M.snippet(content, segs, m, max)
    max = max or M.SNIPPET_BYTES
    local seg = segs[m.seg]
    local before = { content:sub(seg.s, m.s - 1) }
    local len = #before[1]
    local i = m.seg - 1
    while len < max * 2 and i >= 1 do
        local sg = segs[i]
        if sg.text then
            local t = content:sub(sg.s, sg.e)
            table.insert(before, 1, t)
            len = len + #t
        elseif sg.tag and BLOCK_TAGS[sg.tag] then
            break
        end
        i = i - 1
    end
    local after = { content:sub(m.e + 1, seg.e) }
    len = #after[1]
    i = m.seg + 1
    while len < max * 2 and i <= #segs do
        local sg = segs[i]
        if sg.text then
            local t = content:sub(sg.s, sg.e)
            after[#after + 1] = t
            len = len + #t
        elseif sg.tag and BLOCK_TAGS[sg.tag] then
            break
        end
        i = i + 1
    end

    local b = squash(table.concat(before)):gsub("^ ", "")
    local a = squash(table.concat(after)):gsub(" $", "")
    local cut = lastSentenceEnd(b)
    if cut then b = b:sub(cut) end
    if #b > max then b = "…" .. M.utf8Tail(b, max):gsub("^ ", "") end
    local stop = firstSentenceEnd(a)
    if stop and stop <= max then
        a = a:sub(1, stop)
    elseif #a > max then
        a = M.utf8Head(a, max):gsub(" $", "") .. "…"
    end
    return b .. "[" .. squash(content:sub(m.s, m.e)) .. "]" .. a
end

--- Text of a match as shown to the user.
M.displayText = squash

-- ---------------------------------------------------------------------------
-- Archive access (needs KOReader)
-- ---------------------------------------------------------------------------

-- Already compressed: deflating these again costs time and saves nothing.
local STORED = {}
for _, ext in ipairs{ "jpg", "jpeg", "png", "gif", "webp", "woff", "woff2", "mp3", "m4a", "mp4" } do
    STORED[ext] = true
end

local function openReader(path)
    local reader = require("ffi/archiver").Reader:new()
    if not reader:open(path) then
        return nil, reader.err or "cannot open the book"
    end
    return reader
end

local function extract(reader, entry)
    if tonumber(entry.size) == 0 then return "" end
    return reader:extractToMemory(entry.index or entry.path)
end

--- Lists the book's files and works out the reading order, without reading chapters.
-- @treturn table book = { path, count, bytes, mimetype, order = { [path] = position },
--                         base = { [path] = text bytes before it }, text_bytes }
function M.inspect(path)
    local reader, err = openReader(path)
    if not reader then return nil, err end
    local book = { path = path, count = 0, bytes = 0, order = {}, base = {}, text_bytes = 0 }
    local texts, special = {}, {}
    for entry in reader:iterate() do
        if entry.mode == "file" then
            local p, size = entry.path, tonumber(entry.size) or 0
            book.count = book.count + 1
            book.bytes = book.bytes + size
            if M.isTextEntry(p) then
                texts[#texts + 1] = { path = p, size = size, index = #texts + 1 }
            elseif p == "mimetype" or p == "META-INF/container.xml" or p:lower():match("%.opf$") then
                special[#special + 1] = entry
            end
        end
    end
    err = reader.err
    local files = {}
    if not err then
        for _, entry in ipairs(special) do files[entry.path] = extract(reader, entry) end
    end
    reader:close()
    if err then return nil, err end
    book.mimetype = files["mimetype"]
    local spine = M.spineOrder(files)
    table.sort(texts, function(a, b)
        local sa, sb = spine and spine[a.path], spine and spine[b.path]
        if sa and sb then return sa < sb end
        if sa or sb then return sa ~= nil end
        return a.index < b.index
    end)
    for i, t in ipairs(texts) do
        book.order[t.path] = i
        if not spine or spine[t.path] then
            book.base[t.path] = book.text_bytes
            book.text_bytes = book.text_bytes + t.size
        end
    end
    return book
end

--- Calls fn(path, content) for every chapter, in archive order.
-- progress(done, total) is called per file; returning false stops (nil, M.STOPPED).
function M.eachChapter(book, fn, progress)
    local reader, err = openReader(book.path)
    if not reader then return nil, err end
    local done = 0
    for entry in reader:iterate() do
        if entry.mode == "file" then
            done = done + 1
            if M.isTextEntry(entry.path) then
                local content = extract(reader, entry)
                if not content then
                    err = reader.err
                    reader:close()
                    return nil, "cannot read " .. entry.path .. (err and (": " .. err) or "")
                end
                fn(entry.path, content)
            end
            if progress and progress(done, book.count) == false then
                reader:close()
                return nil, M.STOPPED
            end
        end
    end
    err = reader.err
    reader:close()
    if err then return nil, err end
    return true
end

--- Rewrites the book: transform(path, content) returns a chapter's new content.
--- Writes a temporary file, checks it, then renames it over the original, so the
--- original is untouched if anything fails or progress() returns false.
function M.rewrite(book, transform, progress)
    local path = book.path
    local tmp = path .. ".termreplace-tmp"
    os.remove(tmp)
    local reader, rerr = openReader(path)
    if not reader then return nil, rerr end
    local writer = require("ffi/archiver").Writer:new()
    if not writer:open(tmp, "epub") then
        reader:close()
        return nil, writer.err or "cannot create a temporary file"
    end
    local function fail(err)
        writer:close()
        reader:close()
        os.remove(tmp)
        return nil, err
    end
    local method
    local count, bytes = 0, 0
    local function add(name, content, new_method)
        if method ~= new_method then
            if not writer:setZipCompression(new_method) then return false end
            method = new_method
        end
        count, bytes = count + 1, bytes + #content
        return writer:addFileFromMemory(name, content)
    end
    -- EPUB OCF: "mimetype" must be the first entry, stored uncompressed
    if book.mimetype and not add("mimetype", book.mimetype, "store") then
        return fail(writer.err or "write failed")
    end
    local done = 0
    for entry in reader:iterate() do
        if entry.mode == "file" then
            done = done + 1
            if not (entry.path == "mimetype" and book.mimetype) then
                local content = extract(reader, entry)
                if not content then return fail("cannot read " .. entry.path) end
                if M.isTextEntry(entry.path) then
                    content = transform(entry.path, content)
                end
                local ext = entry.path:lower():match("%.(%w+)$")
                if not add(entry.path, content, STORED[ext or ""] and "store" or "deflate") then
                    return fail(writer.err or "write failed")
                end
            end
            if progress and progress(done, book.count) == false then
                return fail(M.STOPPED)
            end
        end
    end
    if reader.err then return fail(reader.err) end
    writer:close()
    reader:close()
    -- make sure what we wrote reads back before touching the original
    local check = openReader(tmp)
    local check_count, check_bytes = 0, 0
    if check then
        for entry in check:iterate() do
            if entry.mode == "file" then
                check_count = check_count + 1
                check_bytes = check_bytes + (tonumber(entry.size) or 0)
            end
        end
        check:close()
    end
    if count ~= book.count or check_count ~= count or check_bytes ~= bytes then
        os.remove(tmp)
        return nil, "the rewritten book did not pass the check"
    end
    local renamed, err = os.rename(tmp, path)
    if not renamed then
        os.remove(tmp)
        return nil, err or "cannot replace the book file"
    end
    return true
end

-- ---------------------------------------------------------------------------
-- Searching
-- ---------------------------------------------------------------------------

--- Finds the places where rule.find appears.
-- opts.list: collect occurrences for the picker, in reading order, up to opts.limit
-- opts.variants: collect the distinct matched texts with their counts instead
-- @treturn table { total, existing = occurrences of the new term,
--                  occs = { { key, text, label } }, variants = { { key, text, count } },
--                  too_many = true when the list would exceed opts.limit }
function M.scan(book, rule, opts, progress)
    opts = opts or {}
    local cm = M.compile(rule)
    local new_cm = not opts.skip_existing and M.compile(M.reverse(rule)) or nil
    local res = { total = 0, existing = 0 }
    local list = opts.list and {} or nil
    local by_text, variants = {}, opts.variants and {} or nil
    local limit = opts.limit or math.huge
    local ok, err = M.eachChapter(book, function(path, content)
        local matches, segs = M.findIn(content, cm)
        res.total = res.total + #matches
        if list and #list + #matches > limit then
            list, res.too_many = nil, true
        end
        for n, m in ipairs(matches) do
            if list then
                local base = book.base[path]
                list[#list + 1] = {
                    key = path .. ":" .. n, path = path,
                    order = book.order[path] or 0, n = n,
                    text = M.snippet(content, segs, m),
                    label = base and book.text_bytes > 0
                        and math.floor(100 * (base + m.s) / book.text_bytes) .. "%" or nil,
                }
            elseif variants then
                local raw = content:sub(m.s, m.e)
                local v = by_text[raw]
                if v then
                    v.count = v.count + 1
                elseif #variants >= limit then
                    variants, res.too_many = nil, true
                else
                    v = { key = raw, text = squash(raw), count = 1 }
                    by_text[raw] = v
                    variants[#variants + 1] = v
                end
            end
        end
        if new_cm then
            res.existing = res.existing + #(M.findIn(content, new_cm))
        end
    end, progress)
    if not ok then return nil, err end
    if list then
        table.sort(list, function(a, b)
            if a.order ~= b.order then return a.order < b.order end
            return a.n < b.n
        end)
        res.occs = list
    end
    if variants then
        table.sort(variants, function(a, b)
            if a.count ~= b.count then return a.count > b.count end
            return a.key < b.key
        end)
        res.variants = variants
    end
    return res
end

-- ---------------------------------------------------------------------------
-- Changing, with undo records
-- ---------------------------------------------------------------------------

function M.newBatch()
    return { all = {}, counts = {}, recs = {} }
end

function M.batchIsEmpty(batch)
    return #batch.recs == 0 and next(batch.all or {}) == nil
end

-- Notes where the inserted texts are. original(i) is the text match i had when
-- it differs from the rule's term; new_cm finds the new term (nil for removals).
local function recordPlaces(batch, path, new, placed, new_cm, original)
    if not new_cm then
        for _, p in ipairs(placed) do
            local b, a = contextAt(new, p.s, p.e, M.REMOVAL_CONTEXT_BYTES)
            batch.recs[#batch.recs + 1] = { p = path, s = p.s, b = b, a = a, o = original(p.i) }
        end
        return
    end
    local index_at = {}
    local after = M.findIn(new, new_cm)
    for i, m in ipairs(after) do index_at[m.s] = i end
    local compact = #after == #placed
    for _, p in ipairs(placed) do
        if not index_at[p.s] or original(p.i) then compact = false break end
    end
    if compact then
        batch.all[path] = #placed
        return
    end
    batch.counts[path] = #after
    for _, p in ipairs(placed) do
        local b, a = contextAt(new, p.s, p.e)
        batch.recs[#batch.recs + 1] = { p = path, i = index_at[p.s], b = b, a = a, o = original(p.i) }
    end
end

--- Applies rules, in order, to every chapter.
-- changes = { { rule, keys = set of occurrence keys, texts = set of matched texts } }
-- (neither keys nor texts: every place)
-- write = false only counts, without touching the book.
-- @treturn table counts per change
-- @treturn table batches per change
function M.apply(book, changes, write, progress)
    local counts, batches, compiled = {}, {}, {}
    for c, change in ipairs(changes) do
        counts[c], batches[c] = 0, M.newBatch()
        compiled[c] = {
            cm = M.compile(change.rule),
            new_cm = M.compile(M.reverse(change.rule)),
            find = xmlEscape(change.rule.find),
        }
    end
    local function transform(path, content)
        for c, change in ipairs(changes) do
            local k = compiled[c]
            local matches = M.findIn(content, k.cm)
            if #matches > 0 then
                local old = content
                local new, n, placed = M.replaceAt(old, matches, function(i, m)
                    if change.keys and not change.keys[path .. ":" .. i] then return nil end
                    if change.texts and not change.texts[old:sub(m.s, m.e)] then return nil end
                    return k.cm.repl
                end)
                if n > 0 then
                    counts[c] = counts[c] + n
                    if write then
                        recordPlaces(batches[c], path, new, placed, k.new_cm, function(i)
                            local text = old:sub(matches[i].s, matches[i].e)
                            -- removals always keep their text: it may be a wildcard match
                            if text ~= k.find or not k.new_cm then return text end
                        end)
                    end
                    content = new
                end
            end
        end
        return content
    end
    local ok, err
    if write then
        ok, err = M.rewrite(book, transform, progress)
    else
        ok, err = M.eachChapter(book, transform, progress)
    end
    if not ok then return nil, err end
    return counts, batches
end

--- Adds a batch to a rule's history. Chapters where every occurrence belongs to
--- the new batch replace what older batches knew about them (this happens when
--- the rule is re-applied to a fresh copy of the book).
function M.mergeHistory(batches, batch)
    local res = {}
    for _, b in ipairs(batches or {}) do
        local kept = { all = {}, counts = b.counts, recs = {} }
        for p, n in pairs(b.all or {}) do
            if not batch.all[p] then kept.all[p] = n end
        end
        for _, r in ipairs(b.recs) do
            if not batch.all[r.p] then kept.recs[#kept.recs + 1] = r end
        end
        if not M.batchIsEmpty(kept) then res[#res + 1] = kept end
    end
    if not M.batchIsEmpty(batch) then res[#res + 1] = batch end
    return res
end

-- ---------------------------------------------------------------------------
-- Finding changed places again (undo)
-- ---------------------------------------------------------------------------

-- batches -> { [path] = { recs = { { r, count } }, all = n } }
local function historyByPath(batches)
    local by_path = {}
    local function at(p)
        by_path[p] = by_path[p] or { recs = {}, all = 0 }
        return by_path[p]
    end
    for _, b in ipairs(batches) do
        for p, n in pairs(b.all or {}) do
            local h = at(p)
            h.all = h.all + n
        end
        for _, r in ipairs(b.recs) do
            table.insert(at(r.p).recs, { r = r, count = b.counts and b.counts[r.p] })
        end
    end
    return by_path
end

-- Nearest unused candidate to want_pos.
local function nearest(candidates, used, want_pos)
    local best, best_d
    for _, c in ipairs(candidates or {}) do
        if not used[c] then
            local d = math.abs(c - (want_pos or c))
            if not best or d < best_d then best, best_d = c, d end
        end
    end
    return best
end

-- Which of the new term's matches in one chapter are in its history h.
-- Returns { all = true } or { [index] = original text or true }, the number
-- found, the records not found, and the number of compact places not found.
local function locate(content, h, matches)
    if #h.recs == 0 and h.all == #matches then
        return { all = true }, h.all, {}, 0
    end
    local by_context = {}
    for i, m in ipairs(matches) do
        local b, a = contextAt(content, m.s, m.e)
        local k = b .. "\0" .. a
        by_context[k] = by_context[k] or {}
        table.insert(by_context[k], i)
    end
    local used, found, n = {}, {}, 0
    local function take(i, r)
        used[i] = true
        found[i] = r and r.o or true
        n = n + 1
    end
    -- 1. same surrounding text, nearest position
    local rest, lost = {}, {}
    for _, x in ipairs(h.recs) do
        local i = nearest(by_context[x.r.b .. "\0" .. x.r.a], used, x.r.i)
        if i then take(i, x.r) else rest[#rest + 1] = x end
    end
    -- 2. the text around it changed, but the chapter still has the same number
    --    of occurrences: trust the position
    for _, x in ipairs(rest) do
        local i = x.r.i
        if i and x.count == #matches and not used[i] then take(i, x.r) else lost[#lost + 1] = x.r end
    end
    -- 3. places stored only as a count: all the others, if the number fits
    if h.all > 0 then
        if #matches - n == h.all then
            for i = 1, #matches do
                if not used[i] then take(i) end
            end
        else
            return found, n, lost, h.all
        end
    end
    return found, n, lost, 0
end

-- Removals leave nothing to search for: look for the two sides meeting.
-- Returns { { pos, text } } (insert text before byte pos) and the lost records.
local function locateRemoved(content, h)
    local inserts, lost, used = {}, {}, {}
    for order, x in ipairs(h.recs) do
        local r = x.r
        local joined = r.b .. r.a
        local best, best_d
        local init = 1
        while joined ~= "" do
            local s = content:find(joined, init, true)
            if not s then break end
            local pos = s + #r.b
            local d = math.abs(pos - r.s)
            -- several removals side by side share one position
            if (not used[pos] or used[pos] == r.s) and (not best or d < best_d) then
                best, best_d = pos, d
            end
            init = s + 1
        end
        if best then
            used[best] = r.s
            inserts[#inserts + 1] = { pos = best, text = r.o, order = order }
        else
            lost[#lost + 1] = r
        end
    end
    table.sort(inserts, function(a, b)
        if a.pos ~= b.pos then return a.pos < b.pos end
        return a.order < b.order
    end)
    return inserts, lost
end

--- Finds the places an applied rule changed.
-- @treturn table { total = occurrences of the new term, matched, unmatched,
--                  places = { [path] = see locate/locateRemoved }, lost = batch }
function M.findPlaces(book, rule, batches, progress)
    local by_path = historyByPath(batches)
    local removal = (rule.replace or "") == ""
    local cm = M.compile(M.reverse(rule))
    local res = { total = 0, matched = 0, unmatched = 0, places = {}, lost = M.newBatch() }
    local function lose(path, recs, all)
        for _, r in ipairs(recs) do
            -- the index no longer means anything
            table.insert(res.lost.recs, { p = r.p, s = r.s, b = r.b, a = r.a, o = r.o })
        end
        if all > 0 then res.lost.all[path] = all end
        res.unmatched = res.unmatched + #recs + all
    end
    local ok, err = M.eachChapter(book, function(path, content)
        local h = by_path[path]
        by_path[path] = nil
        if removal then
            if h then
                local inserts, lost = locateRemoved(content, h)
                if #inserts > 0 then res.places[path] = inserts end
                res.matched = res.matched + #inserts
                lose(path, lost, 0)
            end
            return
        end
        local matches = M.findIn(content, cm)
        res.total = res.total + #matches
        if h then
            local found, n, lost, lost_all = locate(content, h, matches)
            if n > 0 then res.places[path] = found end
            res.matched = res.matched + n
            lose(path, lost, lost_all)
        end
    end, progress)
    if not ok then return nil, err end
    for path, h in pairs(by_path) do -- chapters that are gone
        local recs = {}
        for _, x in ipairs(h.recs) do recs[#recs + 1] = x.r end
        lose(path, recs, h.all)
    end
    return res
end

local function placeAt(places, i)
    if not places then return nil end
    return places.all or places[i]
end

--- True when occurrence n of the new term in path is one of the found places.
function M.isPlace(found, path, n)
    return placeAt(found.places[path], n) ~= nil
end

--- Changes places found by findPlaces back to the original text, or to new_term.
-- keys: set of occurrence keys to change (nil: exactly the found places)
-- @treturn int number of places changed
-- @treturn table batch of the places that still have the rule's new term
-- @treturn table batch for new_term (empty when changing back)
function M.changePlaces(book, rule, found, keys, new_term, progress)
    local cm = M.compile(M.reverse(rule))
    local original = xmlEscape(rule.find)
    local repl = new_term and xmlEscape(new_term)
    local new_cm = new_term and M.compile{
        find = new_term, raw = true,
        whole_word = rule.whole_word, case_sensitive = rule.case_sensitive,
    }
    local total, left, switched = 0, found.lost, M.newBatch()
    local ok, err = M.rewrite(book, function(path, content)
        local places = found.places[path]
        if not cm then -- removal: put the texts back
            if not places then return content end
            local out, pos = {}, 1
            for _, ins in ipairs(places) do
                out[#out + 1] = content:sub(pos, ins.pos - 1)
                out[#out + 1] = ins.text
                pos = ins.pos
            end
            out[#out + 1] = content:sub(pos)
            total = total + #places
            return table.concat(out)
        end
        if not places and not keys then return content end
        local matches = M.findIn(content, cm)
        local new, n, placed, kept = M.replaceAt(content, matches, function(i)
            local place = placeAt(places, i)
            if keys then
                if not keys[path .. ":" .. i] then return nil end
            elseif not place then
                return nil
            end
            if repl then return repl end
            if type(place) == "string" then return place end
            -- a wildcard term is a pattern, not the original text
            if not rule.wildcard then return original end
        end)
        total = total + n
        if n > 0 and new_cm then
            recordPlaces(switched, path, new, placed, new_cm, function(i)
                local place = placeAt(places, i)
                if type(place) == "string" then return place end
            end)
        end
        if places then -- remember the found places that were left alone
            local rest = {}
            for i = 1, #matches do
                local place = kept[i] and placeAt(places, i)
                if place then rest[#rest + 1] = { i = i, s = kept[i], place = place } end
            end
            if #rest > 0 then
                local index_at = {}
                local after = M.findIn(new, cm)
                for i, m in ipairs(after) do index_at[m.s] = i end
                left.counts[path] = #after
                for _, x in ipairs(rest) do
                    local m = matches[x.i]
                    local b, a = contextAt(new, x.s, x.s + m.e - m.s)
                    table.insert(left.recs, {
                        p = path, i = index_at[x.s], b = b, a = a,
                        o = type(x.place) == "string" and x.place or nil,
                    })
                end
            end
        end
        return new
    end, progress)
    if not ok then return nil, err end
    return total, left, switched
end

-- ---------------------------------------------------------------------------
-- Plain file helpers
-- ---------------------------------------------------------------------------

function M.fileExists(path)
    local f = io.open(path, "rb")
    if f then f:close() return true end
    return false
end

--- Copies src to dst through a temporary file, so dst is never half-written.
function M.copyFile(src, dst)
    local fin, err = io.open(src, "rb")
    if not fin then return nil, err end
    local tmp = dst .. ".termreplace-tmp"
    local fout
    fout, err = io.open(tmp, "wb")
    if not fout then fin:close() return nil, err end
    local ok = true
    while ok do
        local chunk = fin:read(1024 * 1024)
        if not chunk then break end
        ok, err = fout:write(chunk)
    end
    fin:close()
    local closed, close_err = fout:close()
    if not ok or not closed then
        os.remove(tmp)
        return nil, err or close_err or "write failed"
    end
    ok, err = os.rename(tmp, dst)
    if not ok then os.remove(tmp) return nil, err end
    return true
end

function M.backupPath(path)
    return path .. ".orig"
end

--- Copies the book to <book>.orig unless a backup already exists.
-- @treturn bool ok
-- @treturn bool|string true when the backup was made now, or the error
function M.backupOnce(path)
    local bak = M.backupPath(path)
    if M.fileExists(bak) then return true, false end
    local ok, err = M.copyFile(path, bak)
    if not ok then return nil, err end
    return true, true
end

return M
