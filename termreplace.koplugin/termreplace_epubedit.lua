--[[--
Term replacement inside EPUB files.

The text functions (buildMatcher, replaceInMarkup, isTextEntry) are pure Lua and
can be tested without KOReader. prepare/commit use KOReader's ffi/archiver
(libarchive), which is only required when they are called.

@module termreplace_epubedit
]]

local M = {}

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

--- Builds a function(text) -> new_text, count that replaces rule.find with
--- rule.replace in a run of XML character data.
-- rule = { find = string, replace = string, whole_word = bool, case_sensitive = bool }
-- whole_word only applies at edges that are ASCII letters/digits/underscore, so
-- CJK terms and terms ending in punctuation ("Mr.") still match.
function M.buildMatcher(rule)
    local find = rule.find or ""
    if find == "" then
        return function(text) return text, 0 end
    end
    local repl = xmlEscape(rule.replace or "")
    local pat = patternEscape(xmlEscape(find))
    if rule.case_sensitive == false then
        -- only ASCII letters are folded; patternEscape never puts a letter after %
        pat = pat:gsub("%a", function(c) return "[" .. c:lower() .. c:upper() .. "]" end)
    end
    if rule.whole_word ~= false then
        if isWordChar(find:sub(1, 1)) then pat = "%f[%w_]" .. pat end
        if isWordChar(find:sub(-1)) then pat = pat .. "%f[^%w_]" end
    end
    return function(text)
        return text:gsub(pat, function() return repl end)
    end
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

--- Applies matcher to the character data of an (X)HTML/XML document only:
--- tags, attributes, comments, CDATA, <script> and <style> are left untouched.
-- @treturn string new content
-- @treturn int number of replacements
function M.replaceInMarkup(content, matcher)
    local out, total = {}, 0
    local pos, len = 1, #content
    while pos <= len do
        local lt = content:find("<", pos, true)
        local text_end = (lt or len + 1) - 1
        if text_end >= pos then
            local new, n = matcher(content:sub(pos, text_end))
            out[#out + 1] = new
            total = total + n
        end
        if not lt then break end
        local close
        if content:sub(lt, lt + 3) == "<!--" then
            local _, e = content:find("-->", lt + 4, true)
            close = e
        elseif content:sub(lt, lt + 8) == "<![CDATA[" then
            local _, e = content:find("]]>", lt + 9, true)
            close = e
        else
            close = findTagEnd(content, lt)
            local tag = content:match("^<%s*([%w]+)", lt)
            tag = tag and tag:lower()
            if (tag == "script" or tag == "style") and content:sub(close - 1, close - 1) ~= "/" then
                local s = content:find("</%s*" .. tag .. "%s*>", close + 1)
                if not s then
                    s = content:lower():find("</%s*" .. tag .. "%s*>", close + 1)
                end
                if s then close = s - 1 end -- the closing tag itself is copied next round
            end
        end
        close = close or len
        out[#out + 1] = content:sub(lt, close)
        pos = close + 1
    end
    return table.concat(out), total
end

--- True for archive entries whose text should be rewritten.
function M.isTextEntry(path)
    local p = path:lower()
    return p:match("%.x?html?$") ~= nil or p:match("%.ncx$") ~= nil
end

--- Applies rules, in order, to one entry's content.
-- @treturn string content
-- @treturn table per-rule {count, existing}
function M.applyRules(content, rules, matchers, existing_matchers)
    local stats = {}
    for i = 1, #rules do
        local existing = 0
        if existing_matchers[i] then
            local _, c = M.replaceInMarkup(content, existing_matchers[i])
            existing = c
        end
        local new, c = M.replaceInMarkup(content, matchers[i])
        if c > 0 then content = new end
        stats[i] = { count = c, existing = existing }
    end
    return content, stats
end

local function compileRules(rules)
    local matchers, existing_matchers = {}, {}
    for i, rule in ipairs(rules) do
        matchers[i] = M.buildMatcher(rule)
        if rule.replace and rule.replace ~= "" then
            -- counts places where the replacement text already exists
            existing_matchers[i] = M.buildMatcher{
                find = rule.replace, replace = rule.replace,
                whole_word = rule.whole_word, case_sensitive = rule.case_sensitive,
            }
        end
    end
    return matchers, existing_matchers
end

-- ---------------------------------------------------------------------------
-- Archive I/O (needs KOReader)
-- ---------------------------------------------------------------------------

--- Reads the whole EPUB into memory and applies the rules.
-- @treturn table job = { entries = {{path, content}}, total, files, per_rule = {{count, existing}} }
-- @treturn string error
function M.prepare(path, rules)
    local Archiver = require("ffi/archiver")
    local reader = Archiver.Reader:new()
    if not reader:open(path) then
        return nil, reader.err or "cannot open archive"
    end
    local matchers, existing_matchers = compileRules(rules)
    local job = { entries = {}, total = 0, files = 0, per_rule = {} }
    for i = 1, #rules do job.per_rule[i] = { count = 0, existing = 0 } end

    for entry in reader:iterate() do
        if entry.mode == "file" then
            local content
            if tonumber(entry.size) == 0 then
                content = ""
            else
                content = reader:extractToMemory(entry.path)
            end
            if content == nil then
                local err = reader.err
                reader:close()
                return nil, "cannot read " .. entry.path .. (err and (": " .. err) or "")
            end
            if M.isTextEntry(entry.path) then
                local new, stats = M.applyRules(content, rules, matchers, existing_matchers)
                local changed = false
                for i, s in ipairs(stats) do
                    job.per_rule[i].count = job.per_rule[i].count + s.count
                    job.per_rule[i].existing = job.per_rule[i].existing + s.existing
                    if s.count > 0 then changed = true end
                    job.total = job.total + s.count
                end
                if changed then job.files = job.files + 1 end
                content = new
            end
            table.insert(job.entries, { path = entry.path, content = content })
        end
    end
    local err = reader.err
    reader:close()
    if err then return nil, err end
    return job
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

--- Writes job.entries as a new EPUB and atomically replaces path with it.
function M.commit(job, path)
    local Archiver = require("ffi/archiver")
    local tmp = path .. ".termreplace-tmp"
    os.remove(tmp)
    local writer = Archiver.Writer:new()
    if not writer:open(tmp, "epub") then
        return nil, writer.err or "cannot create temporary file"
    end
    local ok = true
    local mimetype
    for _, e in ipairs(job.entries) do
        if e.path == "mimetype" then mimetype = e break end
    end
    -- EPUB OCF: "mimetype" must be the first entry, stored uncompressed
    if mimetype then
        ok = writer:setZipCompression("store") and writer:addFileFromMemory("mimetype", mimetype.content)
    end
    ok = ok and writer:setZipCompression("deflate")
    for _, e in ipairs(job.entries) do
        if not ok then break end
        if e ~= mimetype then
            ok = writer:addFileFromMemory(e.path, e.content)
        end
    end
    local err = writer.err
    writer:close()
    if not ok then
        os.remove(tmp)
        return nil, err or "write failed"
    end
    -- make sure what we wrote reads back before touching the original
    if countEntries(tmp) ~= #job.entries then
        os.remove(tmp)
        return nil, "verification of the rewritten book failed"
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
