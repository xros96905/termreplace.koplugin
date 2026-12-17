--[[--
Term replace: rewrite a term throughout the current EPUB from the long-press menu.

Compatibility notes (see README):
* the book is always reloaded through self.ui:reloadDocument(), which SimpleUI
  hooks to keep the reader in place during a reload;
* helper modules use plugin-specific names (termreplace_*) because every
  plugin shares one package.loaded table.

@module koplugin.termreplace
]]

local ButtonDialog = require("ui/widget/buttondialog")
local CheckButton = require("ui/widget/checkbutton")
local ConfirmBox = require("ui/widget/confirmbox")
local DocSettings = require("docsettings")
local Event = require("ui/event")
local InfoMessage = require("ui/widget/infomessage")
local InputDialog = require("ui/widget/inputdialog")
local LuaSettings = require("luasettings")
local MultiConfirmBox = require("ui/widget/multiconfirmbox")
local MultiInputDialog = require("ui/widget/multiinputdialog")
local Trapper = require("ui/trapper")
local UIManager = require("ui/uimanager")
local WidgetContainer = require("ui/widget/container/widgetcontainer")
local lfs = require("libs/libkoreader-lfs")
local logger = require("logger")
local util = require("util")
local _ = require("gettext")
local N_ = _.ngettext
local T = require("ffi/util").template

local Edit = require("termreplace_epubedit")
local Picker = require("termreplace_picker")

local GLOSSARY_KEY = "termreplace_glossary"
local BACKUP_KEY = "termreplace_backup" -- global default, off
local HISTORY_FILE = "termreplace_history.lua"
local SNAPSHOT_KEY = "backup_snapshot" -- glossary and history as they were at backup time
local LIST_LIMIT = 3000 -- more places than this can't be listed

-- Survives the plugin re-instantiation done by reloadDocument().
-- file path -> { from = old hash sidecar dir, to = new hash sidecar dir }
local hash_sidecar_moves = {}

local TermReplace = WidgetContainer:extend{
    name = "termreplace",
    is_doc_only = true,
}

function TermReplace:isEpub()
    local doc = self.ui and self.ui.document
    local file = doc and doc.file
    return file ~= nil and file:lower():match("%.epub$") ~= nil
end

function TermReplace:init()
    if not self:isEpub() then return end
    self.ui.menu:registerToMainMenu(self)
    if self.ui.highlight then
        self.ui.highlight:addToHighlightDialog("12_term_replace", function(this)
            return {
                text = _("Replace term…"),
                callback = function()
                    local text = util.cleanupSelectedText(this.selected_text.text)
                    this:onClose()
                    self:showReplaceDialog(text)
                end,
            }
        end)
    end
end

-- ---------------------------------------------------------------------------
-- Small UI helpers
-- ---------------------------------------------------------------------------

local function info(text, timeout)
    UIManager:show(InfoMessage:new{ text = text, timeout = timeout })
end

local function showError(text, err)
    logger.warn("termreplace:", text, err)
    info(err and T("%1\n\n%2", text, tostring(err)) or text)
end

local BAR_CELLS = 16

local function progressText(label, pct)
    local filled = math.floor(pct * BAR_CELLS / 100 + 0.5)
    return T("%1\n\n%2  %3%\n\n%4", label,
        string.rep("▓", filled) .. string.rep("░", BAR_CELLS - filled),
        string.format("%3d", pct), _("Tap to stop"))
end

--- Shows a progress message (inside Trapper:wrap) and returns the callback for
--- the Edit functions. The callback returns false when the user stops.
-- Each update costs 100 ms plus a screen refresh, so at most one per second.
local function progress(label)
    local last_time = os.time()
    Trapper:info(progressText(label, 0))
    return function(done, total)
        local now = os.time()
        if now == last_time then return true end
        last_time = now
        local pct = total > 0 and math.floor(done * 100 / total) or 100
        return Trapper:info(progressText(label, pct), true)
    end
end

function TermReplace:closeMenu()
    self.ui:handleEvent(Event:new("CloseReaderMenu"))
end

local function isRemoval(rule)
    return (rule.replace or "") == ""
end

local function ruleLabel(rule)
    if isRemoval(rule) then return T(_("Remove “%1”"), rule.find) end
    return T("“%1” → “%2”", rule.find, rule.replace)
end

-- Entries that can't simply be applied everywhere.
local function needsReview(rule)
    return rule.partial or rule.wildcard
end

local function placesText(n)
    return T(N_("1 place", "%1 places", n), n)
end

-- ---------------------------------------------------------------------------
-- Glossary (book settings) and change history (separate sidecar file)
-- ---------------------------------------------------------------------------

function TermReplace:getGlossary()
    return self.ui.doc_settings:readSetting(GLOSSARY_KEY) or {}
end

function TermReplace:saveGlossary(glossary)
    if #glossary == 0 then
        self.ui.doc_settings:delSetting(GLOSSARY_KEY)
    else
        self.ui.doc_settings:saveSetting(GLOSSARY_KEY, glossary)
    end
end

local function sameRule(a, b)
    return a.find == b.find and a.replace == b.replace
        and (a.case_sensitive ~= false) == (b.case_sensitive ~= false)
        and (a.whole_word ~= false) == (b.whole_word ~= false)
        and (a.wildcard or false) == (b.wildcard or false)
end

local id_counter = 0
local function newId()
    id_counter = id_counter + 1
    return string.format("%d-%d-%d", os.time(), math.random(1000, 9999), id_counter)
end

function TermReplace:history()
    if not self._history then
        local dir = DocSettings:getSidecarDir(self.ui.document.file)
        util.makePath(dir)
        self._history = LuaSettings:open(dir .. "/" .. HISTORY_FILE)
    end
    return self._history
end

--- The batches stored for a glossary entry (don't modify them).
function TermReplace:getHistory(id)
    return id and self:history():readSetting(id) or nil
end

function TermReplace:setHistory(id, batches)
    local h = self:history()
    local list = {}
    for _, b in ipairs(batches or {}) do
        if not Edit.batchIsEmpty(b) then list[#list + 1] = b end
    end
    if #list > 0 then
        h:saveSetting(id, list)
    else
        h:delSetting(id)
    end
    h:flush()
end

--- Adds the rule to the glossary (or finds the identical entry) and stores
--- the batch of changed places for precise undo.
function TermReplace:recordRule(rule, batch, partial)
    local glossary = self:getGlossary()
    local entry
    for _, g in ipairs(glossary) do
        if sameRule(g, rule) then entry = g break end
    end
    if not entry then
        entry = {
            find = rule.find,
            replace = rule.replace,
            whole_word = rule.whole_word ~= false,
            case_sensitive = rule.case_sensitive ~= false,
            wildcard = rule.wildcard or nil,
        }
        table.insert(glossary, entry)
    end
    entry.id = entry.id or newId()
    if partial then entry.partial = true end
    self:saveGlossary(glossary)
    self:setHistory(entry.id, Edit.mergeHistory(self:getHistory(entry.id), batch))
end

function TermReplace:removeEntry(entry)
    local glossary = self:getGlossary()
    for i = #glossary, 1, -1 do
        local g = glossary[i]
        if (entry.id and g.id == entry.id) or (not entry.id and sameRule(g, entry)) then
            table.remove(glossary, i)
        end
    end
    self:saveGlossary(glossary)
    if entry.id then self:setHistory(entry.id, nil) end
end

--- Remembers the glossary and history next to a new backup, so that restoring
--- it also brings back the entries that were already applied by then.
function TermReplace:saveSnapshot()
    local glossary = util.tableDeepCopy(self:getGlossary())
    local history = {}
    for _, g in ipairs(glossary) do
        if g.id then history[g.id] = self:getHistory(g.id) end
    end
    local h = self:history()
    h:saveSetting(SNAPSHOT_KEY, { glossary = glossary, history = history })
    h:flush()
end

function TermReplace:restoreSnapshot()
    for _, g in ipairs(self:getGlossary()) do
        if g.id then self:setHistory(g.id, nil) end
    end
    local snapshot = self:history():readSetting(SNAPSHOT_KEY)
    if snapshot then
        for id, batches in pairs(snapshot.history) do self:setHistory(id, batches) end
    end
    self:saveGlossary(snapshot and util.tableDeepCopy(snapshot.glossary) or {})
end

-- ---------------------------------------------------------------------------
-- Searching and changing the book (call inside Trapper:wrap)
-- ---------------------------------------------------------------------------

--- Runs fn(book, progress) with a progress message.
-- fn returns a first value that is nil on failure, then the error.
-- @return what fn returned, or nil after telling the user what went wrong
function TermReplace:search(fn)
    Trapper:setPausedText(_("Stop searching this book?"), _("Stop"), _("Continue"))
    local ok, a, b = pcall(function()
        local on_progress = progress(_("Searching this book…"))
        local book, err = Edit.inspect(self.ui.document.file)
        if not book then return nil, err end
        return fn(book, on_progress)
    end)
    Trapper:clear()
    if ok and a then return a, b end
    local err = b
    if not ok then err = a end
    if err == Edit.STOPPED then
        info(_("Stopped."), 2)
    else
        showError(_("Couldn't read this book."), err)
    end
end

--- Runs fn(book, progress), which rewrites the book, then after(...) with what
--- it returned, and reloads the book.
-- opts.backup: copy the original to <book>.orig first (only once per book)
function TermReplace:change(opts, fn, after)
    local file = self.ui.document.file
    if opts.backup then
        Trapper:info(_("Making a backup of the original book…"))
        local ok, made = Edit.backupOnce(file)
        if not ok then
            Trapper:clear()
            showError(_("Couldn't make a backup. The book wasn't changed."), made)
            return
        end
        if made then self:saveSnapshot() end
    end
    Trapper:setPausedText(_("Stop updating this book?\nIt will be left as it was."), _("Stop"), _("Continue"))
    local old_hash_dir = self:currentHashSidecarDir()
    local ok, a, b, c = pcall(function()
        local on_progress = progress(_("Updating this book…"))
        local book, err = Edit.inspect(file)
        if not book then return nil, err end
        return fn(book, on_progress)
    end)
    Trapper:clear()
    if not (ok and a) then
        local err = b
        if not ok then err = a end
        if err == Edit.STOPPED then
            info(_("Stopped. The book wasn't changed."), 3)
        else
            showError(_("Couldn't update this book. It was left as it was."), err)
        end
        return
    end
    after(a, b, c)
    self:rememberHashSidecarMove(file, old_hash_dir)
    UIManager:nextTick(function() self:reload() end)
end

local function wrapLater(fn)
    -- let the dialog that triggered us close before starting the long work
    UIManager:nextTick(function() Trapper:wrap(fn) end)
end

-- ---------------------------------------------------------------------------
-- Replace
-- ---------------------------------------------------------------------------

function TermReplace:showReplaceDialog(find_text, replace_text)
    local dialog
    local checks = {}
    dialog = MultiInputDialog:new{
        title = _("Replace term"),
        fields = {
            {
                description = _("Find"),
                text = find_text or "",
                hint = _("Term as it appears in the book"),
            },
            {
                description = _("Replace with"),
                text = replace_text or "",
                hint = _("New term (leave empty to remove)"),
            },
        },
        buttons = {
            {
                {
                    text = _("Cancel"),
                    id = "close",
                    callback = function()
                        UIManager:close(dialog)
                    end,
                },
                {
                    text = _("Preview"),
                    is_enter_default = true,
                    callback = function()
                        local fields = dialog:getFields()
                        local find, replace = fields[1], fields[2]
                        if find:gsub("[%s*]", "") == "" then
                            info(_("Enter the term to find."), 2)
                            return
                        end
                        if find == replace then
                            info(_("The new term is the same as the old one."), 2)
                            return
                        end
                        UIManager:close(dialog)
                        self:startReplace({
                            find = find,
                            replace = replace,
                            whole_word = checks.whole_word.checked,
                            case_sensitive = checks.case.checked,
                            wildcard = checks.wildcard.checked and find:find("*", 1, true) ~= nil or nil,
                        }, {
                            choose = checks.choose.checked,
                            backup = checks.backup.checked,
                        })
                    end,
                },
            },
        },
    }
    local function addCheck(key, text, checked)
        checks[key] = CheckButton:new{ text = text, checked = checked, parent = dialog }
        dialog:addWidget(checks[key])
    end
    addCheck("whole_word", _("Whole word only"), true)
    addCheck("case", _("Match case"), true)
    addCheck("wildcard", _("Use * for any text"), false)
    addCheck("choose", _("Choose places to change"), false)
    addCheck("backup", _("Keep a backup of the original book"), G_reader_settings:isTrue(BACKUP_KEY))
    UIManager:show(dialog)
    dialog:onShowKeyboard()
end

local function tooManyText(total)
    return T(_("There are %1 places, too many to list. Use a longer term to see them one by one."), total)
end

--- opts.choose: open the picker; opts.backup: back up this time
-- Terms with a * always show what was found, grouped by text: a * can match
-- real story text.
function TermReplace:startReplace(rule, opts)
    Trapper:wrap(function()
        local res = self:search(function(book, on_progress)
            return Edit.scan(book, rule, {
                list = opts.choose and not rule.wildcard,
                variants = rule.wildcard,
                limit = LIST_LIMIT,
            }, on_progress)
        end)
        if not res then return end
        if res.total == 0 then
            info(T(_("“%1” doesn't appear in this book."), rule.find))
            return
        end
        if rule.wildcard then
            if res.too_many then
                info(_("This matches too many different texts. Use more words around the *."))
                return
            end
            local all, counts = {}, {}
            for _, v in ipairs(res.variants) do
                all[v.key] = true
                counts[v.key] = v.count
                v.label = placesText(v.count)
            end
            Picker.show{
                title = _("Texts found (%1 of %2)"),
                apply_text = isRemoval(rule) and _("Remove selected (%1)") or _("Replace selected (%1)"),
                occurrences = res.variants,
                preselected = all,
                on_done = function(texts)
                    local n = 0
                    for text in pairs(texts) do n = n + counts[text] end
                    self:confirmReplace({ rule = rule, texts = texts }, n, res, opts)
                end,
            }
        elseif res.occs then
            Picker.show{
                title = _("Choose places (%1 of %2)"),
                apply_text = isRemoval(rule) and _("Remove selected (%1)") or _("Replace selected (%1)"),
                occurrences = res.occs,
                on_done = function(keys, n)
                    self:confirmReplace({ rule = rule, keys = keys }, n, res, opts)
                end,
            }
        else
            self:confirmReplace({ rule = rule }, res.total, res, opts)
        end
    end)
end

function TermReplace:confirmReplace(change, n, res, opts)
    local rule, total, existing = change.rule, res.total, res.existing
    local removal = isRemoval(rule)
    local lines = { removal and ruleLabel(rule) .. "?" or ruleLabel(rule), "" }
    if n < total then
        table.insert(lines, T(removal and _("This removes %1 of %2 in this book.") or _("This changes %1 of %2 in this book."),
            n, placesText(total)))
    else
        table.insert(lines, T(removal and _("This removes %1 in this book.") or _("This changes %1 in this book."),
            placesText(n)))
    end
    if res.too_many then
        table.insert(lines, "")
        table.insert(lines, tooManyText(total))
    end
    if existing > 0 then
        table.insert(lines, "")
        table.insert(lines, T(N_(
            "“%2” already appears once in this book. It stays as it is if you change this back later.",
            "“%2” already appears %1 times in this book. Those stay as they are if you change this back later.",
            existing), existing, rule.replace))
    end
    if opts.backup then
        table.insert(lines, "")
        table.insert(lines, _("A backup of the original book will be kept."))
    elseif not Edit.fileExists(Edit.backupPath(self.ui.document.file)) then
        table.insert(lines, "")
        table.insert(lines, _("The book is changed directly (no backup)."))
    end
    UIManager:show(ConfirmBox:new{
        text = table.concat(lines, "\n"),
        ok_text = removal and _("Remove") or _("Replace"),
        ok_callback = function()
            wrapLater(function()
                self:change(opts, function(book, on_progress)
                    return Edit.apply(book, { change }, true, on_progress)
                end, function(_counts, batches)
                    self:recordRule(rule, batches[1], n < total)
                end)
            end)
        end,
    })
end

-- ---------------------------------------------------------------------------
-- Change back (precise undo) and switching to another term
-- ---------------------------------------------------------------------------

local function defaultOpts()
    return { backup = G_reader_settings:isTrue(BACKUP_KEY) }
end

--- Changes the places of an entry back, or to new_term.
-- keys: the places chosen in the picker (nil: exactly the places found)
-- all_places: no occurrence of the entry's new term is left afterwards
function TermReplace:changeEntry(entry, found, keys, all_places, new_term)
    wrapLater(function()
        self:change(defaultOpts(), function(book, on_progress)
            return Edit.changePlaces(book, entry, found, keys, new_term, on_progress)
        end, function(_count, left, switched)
            if new_term then
                self:recordRule({
                    find = entry.find, replace = new_term, wildcard = entry.wildcard,
                    whole_word = entry.whole_word, case_sensitive = entry.case_sensitive,
                }, switched, entry.partial or not all_places)
            end
            -- without history, places may remain that we know nothing about
            local known = entry.id and self:getHistory(entry.id) ~= nil
            if all_places or (known and Edit.batchIsEmpty(left)) then
                self:removeEntry(entry)
            elseif known then
                self:setHistory(entry.id, { left })
            end
        end)
    end)
end

--- Finds the places the entry changed and asks what to do with them.
-- new_term nil: change them back to entry.find
function TermReplace:withRecordedPlaces(entry, new_term)
    local batches = self:getHistory(entry.id) or {}
    -- removed text can't be listed, and a term with * isn't a text to go back to
    local can_choose = not isRemoval(entry) and not entry.wildcard
    if #batches == 0 and not can_choose then
        info(_("The exact places of this entry aren't available, so it can't be changed back."))
        return
    end

    local function openPicker(found)
        Trapper:wrap(function()
            local res = self:search(function(book, on_progress)
                return Edit.scan(book, Edit.reverse(entry),
                    { list = true, limit = LIST_LIMIT, skip_existing = true }, on_progress)
            end)
            if not res then return end
            if res.total == 0 then
                info(T(_("“%1” doesn't appear in this book any more."), entry.replace))
                return
            end
            if not res.occs then
                info(tooManyText(res.total))
                return
            end
            local preselected = {}
            for _, o in ipairs(res.occs) do
                if Edit.isPlace(found, o.path, o.n) then preselected[o.key] = true end
            end
            Picker.show{
                title = new_term and _("Change term (%1 of %2)") or _("Change back (%1 of %2)"),
                apply_text = new_term and _("Change selected (%1)") or _("Change back selected (%1)"),
                occurrences = res.occs,
                preselected = preselected,
                on_done = function(keys, n)
                    self:changeEntry(entry, found, keys, n == res.total, new_term)
                end,
            }
        end)
    end

    Trapper:wrap(function()
        local found = self:search(function(book, on_progress)
            return Edit.findPlaces(book, entry, batches, on_progress)
        end)
        if not found then return end
        if found.matched == 0 then
            if not can_choose then
                info(_("The places couldn't be found, because the text around them changed."))
                return
            end
            UIManager:show(InfoMessage:new{
                text = #batches == 0
                    and _("The exact places of this entry aren't available. Choose them in the list that follows.")
                    or _("The places couldn't be found automatically, because the text around them changed. Choose them in the list that follows."),
                dismiss_callback = function()
                    UIManager:nextTick(function() openPicker(found) end)
                end,
            })
            return
        end
        local text
        if new_term then
            text = T(_("Change %1 from “%2” to “%3”?"), placesText(found.matched), entry.replace, new_term)
        elseif isRemoval(entry) then
            text = T(_("Put back the text removed from %1?"), placesText(found.matched))
        else
            text = T(_("Change %1 back to “%2”?"), placesText(found.matched), entry.find)
        end
        if found.unmatched > 0 then
            text = text .. "\n\n" .. T(N_(
                "1 place couldn't be found automatically, because the text around it changed.",
                "%1 places couldn't be found automatically, because the text around them changed.",
                found.unmatched), found.unmatched)
        end
        local ok_text = new_term and _("Change") or _("Change back")
        local function apply()
            self:changeEntry(entry, found, nil, found.matched == found.total, new_term)
        end
        if can_choose and found.total <= LIST_LIMIT then
            UIManager:show(MultiConfirmBox:new{
                text = text,
                choice1_text = _("Choose places"),
                choice1_callback = function()
                    UIManager:nextTick(function() openPicker(found) end)
                end,
                choice2_text = ok_text,
                choice2_callback = apply,
            })
        else
            UIManager:show(ConfirmBox:new{ text = text, ok_text = ok_text, ok_callback = apply })
        end
    end)
end

function TermReplace:askNewTerm(entry)
    local dialog
    dialog = InputDialog:new{
        title = T(_("Change “%1” to"), entry.replace),
        input = entry.replace,
        buttons = {
            {
                {
                    text = _("Cancel"),
                    id = "close",
                    callback = function() UIManager:close(dialog) end,
                },
                {
                    text = _("Next"),
                    is_enter_default = true,
                    callback = function()
                        local term = dialog:getInputText()
                        if term == "" or term == entry.replace then
                            info(_("Enter a different term."), 2)
                            return
                        end
                        UIManager:close(dialog)
                        self:withRecordedPlaces(entry, term)
                    end,
                },
            },
        },
    }
    UIManager:show(dialog)
    dialog:onShowKeyboard()
end

-- ---------------------------------------------------------------------------
-- Re-apply
-- ---------------------------------------------------------------------------

function TermReplace:reapply(entry)
    self:startReplace(entry, { choose = entry.partial == true, backup = G_reader_settings:isTrue(BACKUP_KEY) })
end

function TermReplace:reapplyAll()
    local changes, skipped = {}, 0
    for _, g in ipairs(self:getGlossary()) do
        if needsReview(g) then skipped = skipped + 1 else changes[#changes + 1] = { rule = g } end
    end
    local skipped_note = skipped > 0 and T(N_(
        "1 entry was skipped, because you need to choose what it changes. Re-apply it on its own.",
        "%1 entries were skipped, because you need to choose what they change. Re-apply them one by one.",
        skipped), skipped) or nil
    if #changes == 0 then
        info(skipped_note or _("The glossary is empty."))
        return
    end
    Trapper:wrap(function()
        local counts = self:search(function(book, on_progress)
            return Edit.apply(book, changes, false, on_progress)
        end)
        if not counts then return end
        local total = 0
        for _, n in ipairs(counts) do total = total + n end
        if total == 0 then
            info(_("Nothing to change: every term in the glossary has already been replaced in this book.")
                .. (skipped_note and ("\n\n" .. skipped_note) or ""))
            return
        end
        local lines = { T(_("Apply the glossary to this book? This changes %1."), placesText(total)), "" }
        for i, change in ipairs(changes) do
            if counts[i] > 0 then
                table.insert(lines, T("%1: %2", ruleLabel(change.rule), placesText(counts[i])))
            end
        end
        if skipped_note then
            table.insert(lines, "")
            table.insert(lines, skipped_note)
        end
        UIManager:show(ConfirmBox:new{
            text = table.concat(lines, "\n"),
            ok_text = _("Apply"),
            ok_callback = function()
                wrapLater(function()
                    self:change(defaultOpts(), function(book, on_progress)
                        return Edit.apply(book, changes, true, on_progress)
                    end, function(done, batches)
                        for i, change in ipairs(changes) do
                            if done[i] > 0 then self:recordRule(change.rule, batches[i]) end
                        end
                    end)
                end)
            end,
        })
    end)
end

-- ---------------------------------------------------------------------------
-- Reload and sidecar handling
-- ---------------------------------------------------------------------------

function TermReplace:reload()
    -- Must go through ReaderUI:reloadDocument (SimpleUI patches it on the
    -- instance so a reload doesn't look like the user closing the book).
    -- Drop crengine's cache explicitly in case a same-length replacement keeps
    -- the file size identical.
    if self.ui.document.invalidateCacheFile then
        pcall(self.ui.document.invalidateCacheFile, self.ui.document)
    end
    self.ui:reloadDocument()
end

-- With "Book metadata location: hash", sidecars are found by a partial MD5 of
-- the file, which changes when the book is rewritten. Keep progress, highlights,
-- the glossary and the history by copying the sidecar to the new hash location.
function TermReplace:currentHashSidecarDir()
    if G_reader_settings:readSetting("document_metadata_folder") ~= "hash" then return end
    return DocSettings:getSidecarDir(self.ui.document.file, "hash")
end

function TermReplace:rememberHashSidecarMove(file, old_dir)
    if not old_dir then return end
    local hsh = util.partialMD5(file)
    if not hsh then return end
    local new_dir = string.format("%s/%s/%s.sdr", DocSettings.getSidecarStorage("hash"), hsh:sub(1, 2), hsh)
    if new_dir ~= old_dir then
        hash_sidecar_moves[file] = { from = old_dir, to = new_dir }
    end
end

local function copyDirFiles(from, to)
    if lfs.attributes(from, "mode") ~= "directory" then return end
    util.makePath(to)
    for name in lfs.dir(from) do
        local src = from .. "/" .. name
        if name ~= "." and name ~= ".." and lfs.attributes(src, "mode") == "file" then
            local ok, err = Edit.copyFile(src, to .. "/" .. name)
            if not ok then logger.warn("termreplace: sidecar copy failed", src, err) end
        end
    end
end

-- KOReader keeps using the old (cached) hash until it restarts, so every close
-- in this session writes to the old sidecar. CloseDocument usually arrives
-- before ReaderUI has saved the settings, so save them now and copy at once
-- (a nextTick copy could be lost when KOReader exits).
function TermReplace:onCloseDocument()
    local file = self.ui.document and self.ui.document.file
    local move = file and hash_sidecar_moves[file]
    if move then
        pcall(self.ui.saveSettings, self.ui)
        copyDirFiles(move.from, move.to)
    end
end

-- ---------------------------------------------------------------------------
-- Menu
-- ---------------------------------------------------------------------------

function TermReplace:showEntryActions(index)
    local entry = self:getGlossary()[index]
    if not entry then return end
    local dialog
    local function btn(text, fn, enabled)
        return {
            text = text,
            enabled = enabled ~= false,
            callback = function()
                UIManager:close(dialog)
                self:closeMenu()
                fn()
            end,
        }
    end
    dialog = ButtonDialog:new{
        title = ruleLabel(entry) .. (entry.partial and ("\n" .. _("(only some places)")) or ""),
        buttons = {
            {
                btn(_("Change back"), function() self:withRecordedPlaces(entry) end),
                btn(_("Re-apply"), function() self:reapply(entry) end),
            },
            {
                btn(_("Use another term…"), function() self:askNewTerm(entry) end, not isRemoval(entry)),
                btn(_("Forget"), function()
                    self:removeEntry(entry)
                    info(_("Removed from the glossary. The book text was not changed."), 3)
                end),
            },
        },
    }
    UIManager:show(dialog)
end

function TermReplace:genGlossaryMenu()
    local items = {}
    for i, entry in ipairs(self:getGlossary()) do
        table.insert(items, {
            text = ruleLabel(entry) .. (entry.partial and (" " .. _("(some places)")) or ""),
            keep_menu_open = true,
            callback = function()
                self:showEntryActions(i)
            end,
        })
    end
    return items
end

function TermReplace:addToMainMenu(menu_items)
    menu_items.termreplace = {
        text = _("Term replace"),
        sorting_hint = "typeset",
        sub_item_table_func = function()
            local glossary_count = #self:getGlossary()
            local file = self.ui.document.file
            return {
                {
                    text = _("Replace term…"),
                    callback = function()
                        self:closeMenu()
                        self:showReplaceDialog()
                    end,
                },
                {
                    text = T(_("Glossary (%1)"), glossary_count),
                    enabled_func = function() return #self:getGlossary() > 0 end,
                    sub_item_table_func = function() return self:genGlossaryMenu() end,
                },
                {
                    text = _("Re-apply whole glossary"),
                    enabled_func = function() return #self:getGlossary() > 0 end,
                    callback = function()
                        self:closeMenu()
                        self:reapplyAll()
                    end,
                    separator = true,
                },
                {
                    text = _("Keep a backup of the original book"),
                    help_text = _("Default for the checkbox in the Replace term dialog. Before the first change to a book, it's copied to <book>.epub.orig, which uses as much storage as the book."),
                    checked_func = function() return G_reader_settings:isTrue(BACKUP_KEY) end,
                    callback = function()
                        G_reader_settings:flipNilOrFalse(BACKUP_KEY)
                    end,
                },
                {
                    text = _("Restore original"),
                    enabled_func = function() return Edit.fileExists(Edit.backupPath(file)) end,
                    callback = function()
                        self:closeMenu()
                        self:confirmRestore()
                    end,
                },
            }
        end,
    }
end

function TermReplace:confirmRestore()
    local file = self.ui.document.file
    UIManager:show(ConfirmBox:new{
        text = _("Put the backed-up original book back? Every replacement made since the backup is undone."),
        ok_text = _("Restore"),
        ok_callback = function()
            local old_hash_dir = self:currentHashSidecarDir()
            local ok, err = Edit.copyFile(Edit.backupPath(file), file)
            if not ok then
                showError(_("Couldn't restore the book."), err)
                return
            end
            self:restoreSnapshot()
            self:rememberHashSidecarMove(file, old_hash_dir)
            self:reload()
        end,
    })
end

return TermReplace
