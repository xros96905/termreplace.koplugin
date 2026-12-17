--[[--
Term replacement inside EPUB files.

Everything except readBook/writeBook is pure Lua and is tested without KOReader
(tests/test_epubedit.lua). readBook/writeBook use KOReader's ffi/archiver
(libarchive), required only when they are called.

Vocabulary:
* book        - { path, list = {entry paths}, entries = {text entries in reading order},
                  by_path, mimetype, spine_bytes }
* occurrence  - one place where a term appears: { entry (index), n (index in that entry),
                  s, e (byte range), key = "entry:n", text?, label?, b?, a? }
* record      - what undo needs to find a changed place again:
                  { p = entry path, i = index among the new term's matches, b, a = context }
* batch       - one application of a rule: { counts = {path = matches of new term}, recs = {record} }

@module termreplace_epubedit
]]

local M = {}

M.STOPPED = "stopped"
M.CONTEXT_BYTES = 24
M.SNIPPET_BYTES = 90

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

--- Compiles a rule into { pat, repl } (repl is XML-escaped), or nil for an empty term.
-- rule = { find, replace, whole_word = true by default, case_sensitive = true by default }
-- whole_word only applies at edges that are ASCII letters/digits/underscore, so CJK
-- terms and terms ending in punctuation ("Mr.") still match.
function M.compile(rule)
    local find = rule.find or ""
    if find == "" then return nil end
    local pat = patternEscape(xmlEscape(find))
    if rule.case_sensitive == false then
        -- only ASCII letters are folded; patternEscape never puts a letter after %
        pat = pat:gsub("%a", function(c) return "[" .. c:lower() .. c:upper() .. "]" end)
    end
    if rule.whole_word ~= false then
        if isWordChar(find:sub(1, 1)) then pat = "%f[%w_]" .. pat end
        if isWordChar(find:sub(-1)) then pat = pat .. "%f[^%w_]" end
    end
    return { pat = pat, repl = xmlEscape(rule.replace or "") }
end

--- The rule that finds the new term of rule (used for records and undo).
function M.reverse(rule)
    return {
        find = rule.replace, replace = rule.find,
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
-- @treturn table segments
function M.findIn(content, cm, segs)
    segs = segs or M.segments(content)
    local res = {}
    if not cm then return res, segs end
    for si, seg in ipairs(segs) do
        if seg.text then
            local text = content:sub(seg.s, seg.e)
            local init = 1
            while init <= #text do
                local s, e = text:find(cm.pat, init)
                if not s then break end
                if e < s then
                    init = s + 1
                else
                    res[#res + 1] = { s = seg.s + s - 1, e = seg.s + e - 1, seg = si }
                    init = e + 1
                end
            end
        end
    end
    return res, segs
end

--- Replaces the matches whose index i satisfies want(i) (all of them when want is nil).
-- @treturn string new content
-- @treturn int number of replacements
-- @treturn table { { s, e, i } } byte range of each inserted text in the new content
function M.replaceAt(content, matches, repl, want)
    local out, placed = {}, {}
    local pos, delta = 1, 0
    for i, m in ipairs(matches) do
        if not want or want(i) then
            out[#out + 1] = content:sub(pos, m.s - 1)
            out[#out + 1] = repl
            local ns = m.s + delta
            placed[#placed + 1] = { s = ns, e = ns + #repl - 1, i = i }
            delta = delta + #repl - (m.e - m.s + 1)
            pos = m.e + 1
        end
    end
    out[#out + 1] = content:sub(pos)
    return table.concat(out), #placed, placed
end

--- Replaces every match of rule in the text of content.
function M.replaceAll(content, rule)
    local cm = M.compile(rule)
    if not cm then return content, 0 end
    local matches = M.findIn(content, cm)
    local new, n = M.replaceAt(content, matches, cm.repl)
    return new, n
end

local function contextAt(content, s, e)
    local c = M.CONTEXT_BYTES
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

--- Sorts book.entries in reading order and sets each entry's .base (bytes of
--- spine text before it) and .in_spine, used for position labels.
function M.orderBook(book, files)
    local order = M.spineOrder(files) or {}
    for i, e in ipairs(book.entries) do
        e.archive_index = i
        e.spine = order[e.path]
    end
    table.sort(book.entries, function(a, b)
        if (a.spine ~= nil) ~= (b.spine ~= nil) then return a.spine ~= nil end
        if a.spine and b.spine and a.spine ~= b.spine then return a.spine < b.spine end
        return a.archive_index < b.archive_index
    end)
    local any_spine = next(order) ~= nil
    local total = 0
    for _, e in ipairs(book.entries) do
        if e.spine or not any_spine then
            e.base = total
            total = total + #e.content
        end
    end
    book.spine_bytes = total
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

-- ---------------------------------------------------------------------------
-- Book-level operations (in memory)
-- ---------------------------------------------------------------------------

--- Every place where rule.find appears, in reading order.
-- opts.snippets: add .text (sentence) and .label (position, e.g. "37%")
-- opts.context:  add .b/.a (raw bytes around the match, for undo matching)
function M.scan(book, rule, opts)
    opts = opts or {}
    local cm = M.compile(rule)
    local occs = {}
    if not cm then return occs end
    for k, e in ipairs(book.entries) do
        local matches, segs = M.findIn(e.content, cm)
        for n, m in ipairs(matches) do
            local o = { entry = k, n = n, s = m.s, e = m.e, key = k .. ":" .. n }
            if opts.snippets then
                o.text = M.snippet(e.content, segs, m)
                if e.base and book.spine_bytes and book.spine_bytes > 0 then
                    o.label = math.floor(100 * (e.base + m.s) / book.spine_bytes) .. "%"
                end
            end
            if opts.context then
                o.b, o.a = contextAt(e.content, m.s, m.e)
            end
            occs[#occs + 1] = o
        end
    end
    return occs
end

--- Applies rule to the book in memory.
-- @param selected nil for every place, or a set of occurrence keys from M.scan
-- @treturn int number of places changed
-- @treturn table batch (records for undo)
function M.applyRule(book, rule, selected)
    local cm = M.compile(rule)
    local batch = { counts = {}, recs = {} }
    if not cm then return 0, batch end
    local new_cm = M.compile(M.reverse(rule))
    local total = 0
    for k, e in ipairs(book.entries) do
        local matches = M.findIn(e.content, cm)
        if #matches > 0 then
            local want = selected and function(i) return selected[k .. ":" .. i] end
            local new, n, placed = M.replaceAt(e.content, matches, cm.repl, want)
            if n > 0 then
                e.content = new
                e.changed = true
                total = total + n
                if new_cm then
                    local after = M.findIn(new, new_cm)
                    local index_at = {}
                    for i, am in ipairs(after) do index_at[am.s] = i end
                    for _, p in ipairs(placed) do
                        local b, a = contextAt(new, p.s, p.e)
                        batch.recs[#batch.recs + 1] = { p = e.path, i = index_at[p.s], b = b, a = a }
                    end
                    batch.counts[e.path] = #after
                end
            end
        end
    end
    return total, batch
end

--- Finds the places listed in the undo records.
-- @param rule the glossary rule (undo looks for rule.replace)
-- @param batches the rule's history
-- @treturn table set of occurrence keys to change back
-- @treturn int matched records
-- @treturn int unmatched records
-- @treturn table occurrences of rule.replace (with .key) in the book
-- Each record gets .key set when it was matched.
function M.matchRecords(book, rule, batches)
    local occs = M.scan(book, M.reverse(rule), { context = true })
    local by_path = {}
    for _, o in ipairs(occs) do
        local path = book.entries[o.entry].path
        by_path[path] = by_path[path] or {}
        table.insert(by_path[path], o)
    end
    local used, keys = {}, {}
    local matched, unmatched = 0, 0
    local function take(r, o)
        used[o] = true
        keys[o.key] = true
        r.key = o.key
        matched = matched + 1
    end
    -- 1. same surrounding text, nearest position
    for _, batch in ipairs(batches) do
        for _, r in ipairs(batch.recs) do
            local best, best_d
            for _, o in ipairs(by_path[r.p] or {}) do
                if not used[o] and o.b == r.b and o.a == r.a then
                    local d = math.abs(o.n - (r.i or o.n))
                    if not best or d < best_d then best, best_d = o, d end
                end
            end
            if best then take(r, best) end
        end
    end
    -- 2. text around it changed, but the chapter still has the same number of
    --    occurrences: trust the position
    for _, batch in ipairs(batches) do
        for _, r in ipairs(batch.recs) do
            if not r.key then
                local list = by_path[r.p] or {}
                local o = r.i and batch.counts[r.p] == #list and list[r.i]
                if o and not used[o] then
                    take(r, o)
                else
                    unmatched = unmatched + 1
                end
            end
        end
    end
    return keys, matched, unmatched, occs
end

-- ---------------------------------------------------------------------------
-- Archive I/O (needs KOReader)
-- ---------------------------------------------------------------------------

local function isOpf(path)
    return path:lower():match("%.opf$") ~= nil
end

--- Reads the text of the book into memory.
-- progress(done, total) is called per archive entry; returning false stops
-- (readBook then returns nil, M.STOPPED).
function M.readBook(path, progress)
    local Archiver = require("ffi/archiver")
    local reader = Archiver.Reader:new()
    if not reader:open(path) then
        return nil, reader.err or "cannot open the book"
    end
    local book = { path = path, list = {}, entries = {}, by_path = {} }
    for entry in reader:iterate() do
        if entry.mode == "file" then book.list[#book.list + 1] = entry.path end
    end
    local files, done, total = {}, 0, #book.list
    for entry in reader:iterate() do
        if entry.mode == "file" then
            done = done + 1
            local p = entry.path
            local is_text = M.isTextEntry(p)
            if is_text or p == "mimetype" or p == "META-INF/container.xml" or isOpf(p) then
                local content
                if tonumber(entry.size) == 0 then
                    content = ""
                else
                    content = reader:extractToMemory(p)
                end
                if content == nil then
                    local err = reader.err
                    reader:close()
                    return nil, "cannot read " .. p .. (err and (": " .. err) or "")
                end
                if is_text then
                    local e = { path = p, content = content }
                    book.entries[#book.entries + 1] = e
                    book.by_path[p] = e
                else
                    files[p] = content
                end
            end
            if progress and progress(done, total) == false then
                reader:close()
                return nil, M.STOPPED
            end
        end
    end
    local err = reader.err
    reader:close()
    if err then return nil, err end
    book.mimetype = files["mimetype"]
    M.orderBook(book, files)
    return book
end

local function countEntries(path)
    local Archiver = require("ffi/archiver")
    local reader = Archiver.Reader:new()
    if not reader:open(path) then return nil end
    local n = 0
    for entry in reader:iterate() do
        if entry.mode == "file" then n = n + 1 end
    end
    reader:close()
    return n
end

--- Writes the book (changed text entries, everything else copied from the
--- original) to a temporary file, checks it, and renames it over path.
-- progress(done, total) returning false stops; the original is untouched and
-- writeBook returns nil, M.STOPPED.
function M.writeBook(book, path, progress)
    local Archiver = require("ffi/archiver")
    local tmp = path .. ".termreplace-tmp"
    os.remove(tmp)
    local reader = Archiver.Reader:new()
    if not reader:open(path) then
        return nil, reader.err or "cannot open the book"
    end
    local writer = Archiver.Writer:new()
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
    -- EPUB OCF: "mimetype" must be the first entry, stored uncompressed
    if book.mimetype then
        if not (writer:setZipCompression("store") and writer:addFileFromMemory("mimetype", book.mimetype)) then
            return fail(writer.err or "write failed")
        end
    end
    if not writer:setZipCompression("deflate") then
        return fail(writer.err or "write failed")
    end
    local done, total = 0, #book.list
    for entry in reader:iterate() do
        if entry.mode == "file" then
            done = done + 1
            if not (entry.path == "mimetype" and book.mimetype) then
                local e = book.by_path[entry.path]
                local content = e and e.content
                if content == nil then
                    if tonumber(entry.size) == 0 then
                        content = ""
                    else
                        content = reader:extractToMemory(entry.path)
                    end
                end
                if content == nil then return fail("cannot read " .. entry.path) end
                if not writer:addFileFromMemory(entry.path, content) then
                    return fail(writer.err or "write failed")
                end
            end
            if progress and progress(done, total) == false then
                return fail(M.STOPPED)
            end
        end
    end
    writer:close()
    reader:close()
    -- make sure what we wrote reads back before touching the original
    if countEntries(tmp) ~= #book.list then
        os.remove(tmp)
        return nil, "the rewritten book did not pass the check"
    end
    local renamed, rerr = os.rename(tmp, path)
    if not renamed then
        os.remove(tmp)
        return nil, rerr or "cannot replace the book file"
    end
    return true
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
    local data = fin:read("*a")
    fin:close()
    local tmp = dst .. ".termreplace-tmp"
    local fout, werr = io.open(tmp, "wb")
    if not fout then return nil, werr end
    local wrote, e2 = fout:write(data)
    fout:close()
    if not wrote then os.remove(tmp) return nil, e2 end
    local ok, rerr = os.rename(tmp, dst)
    if not ok then os.remove(tmp) return nil, rerr end
    return true
end

function M.backupPath(path)
    return path .. ".orig"
end

--- Copies the book to <book>.orig unless a backup already exists.
function M.backupOnce(path)
    local bak = M.backupPath(path)
    if M.fileExists(bak) then return true end
    return M.copyFile(path, bak)
end

return M
