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

--- Shows a progress message (inside Trapper:wrap) and returns the callback
--- for readBook/writeBook. The callback returns false when the user stops.
function TermReplace:progress(label)
    local last = 0
    Trapper:info(progressText(label, 0))
    return function(done, total)
        local pct = total > 0 and math.floor(done * 100 / total) or 100
        if pct >= last + 5 or (pct == 100 and last < 100) then
            last = pct
            return Trapper:info(progressText(label, pct), true)
        end
        return true
    end
end

function TermReplace:closeMenu()
    self.ui:handleEvent(Event:new("CloseReaderMenu"))
end

local function ruleLabel(rule)
    return T("“%1” → “%2”", rule.find, rule.replace)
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

--- A copy of the entry's batches (matchRecords marks the records it matches).
function TermReplace:getHistory(id)
    local list = id and self:history():readSetting(id)
    return list and util.tableDeepCopy(list) or nil
end

function TermReplace:setHistory(id, batches)
    local h = self:history()
    if batches and #batches > 0 then
        h:saveSetting(id, batches)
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
        }
        table.insert(glossary, entry)
    end
    entry.id = entry.id or newId()
    if partial then entry.partial = true end
    self:saveGlossary(glossary)
    if batch and #batch.recs > 0 then
        local batches = self:getHistory(entry.id) or {}
        table.insert(batches, batch)
        self:setHistory(entry.id, batches)
    end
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

-- ---------------------------------------------------------------------------
-- Reading and writing the book (call inside Trapper:wrap)
-- ---------------------------------------------------------------------------

function TermReplace:readBook()
    Trapper:setPausedText(_("Stop searching this book?"), _("Stop"), _("Continue"))
    local ok, book, err = pcall(Edit.readBook, self.ui.document.file, self:progress(_("Searching this book…")))
    if not ok then book, err = nil, book end
    if not book then
        Trapper:clear()
        if err == Edit.STOPPED then
            info(_("Stopped."), 2)
        else
            showError(_("Couldn't read this book."), err)
        end
    end
    return book
end

--- Writes the changed book, runs after() on success, then reloads it.
-- opts.backup: copy the original to <book>.orig first (only once per book)
function TermReplace:writeBook(book, opts, after)
    local file = self.ui.document.file
    if opts.backup then
        Trapper:info(_("Making a backup of the original book…"))
        local ok, err = Edit.backupOnce(file)
        if not ok then
            Trapper:clear()
            showError(_("Couldn't make a backup. The book wasn't changed."), err)
            return
        end
    end
    Trapper:setPausedText(_("Stop updating this book?\nIt will be left as it was."), _("Stop"), _("Continue"))
    local old_hash_dir = self:currentHashSidecarDir()
    local pok, ok, err = pcall(Edit.writeBook, book, file, self:progress(_("Updating this book…")))
    if not pok then ok, err = false, ok end
    Trapper:clear()
    if not ok then
        if err == Edit.STOPPED then
            info(_("Stopped. The book wasn't changed."), 3)
        else
            showError(_("Couldn't update this book. It was left as it was."), err)
        end
        return
    end
    if after then after() end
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
                hint = _("New term"),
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
                        if find == "" then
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
    addCheck("choose", _("Choose places to change"), false)
    addCheck("backup", _("Keep a backup of the original book"), G_reader_settings:isTrue(BACKUP_KEY))
    UIManager:show(dialog)
    dialog:onShowKeyboard()
end

--- opts.choose: open the picker; opts.backup: back up this time
function TermReplace:startReplace(rule, opts)
    Trapper:wrap(function()
        local book = self:readBook()
        if not book then return end
        local occs = Edit.scan(book, rule, { snippets = opts.choose })
        local existing = (rule.replace ~= "") and #Edit.scan(book, Edit.reverse(rule)) or 0
        Trapper:clear()
        if #occs == 0 then
            info(T(_("“%1” doesn't appear in this book."), rule.find))
            return
        end
        if opts.choose then
            Picker.show{
                title = _("Choose places (%1 of %2)"),
                apply_text = _("Replace selected (%1)"),
                occurrences = occs,
                on_done = function(keys, n)
                    self:confirmReplace(book, rule, keys, n, #occs, existing, opts)
                end,
            }
        else
            self:confirmReplace(book, rule, nil, #occs, #occs, existing, opts)
        end
    end)
end

function TermReplace:confirmReplace(book, rule, keys, n, total, existing, opts)
    local lines = { ruleLabel(rule), "" }
    if n == total then
        table.insert(lines, T(_("This changes %1 in this book."), placesText(n)))
    else
        table.insert(lines, T(_("This changes %1 of the %2 places in this book."), placesText(n), total))
    end
    if existing > 0 then
        table.insert(lines, "")
        table.insert(lines, T(N_(
            "“%2” already appears once in this book. It stays as it is if you change this back later.",
            "“%2” already appears %1 times in this book. Those stay as they are if you change this back later.",
            existing), existing, rule.replace))
    end
    table.insert(lines, "")
    if opts.backup then
        table.insert(lines, _("A backup of the original book will be kept."))
    elseif not Edit.fileExists(Edit.backupPath(self.ui.document.file)) then
        table.insert(lines, _("The book is changed directly (no backup)."))
    end
    UIManager:show(ConfirmBox:new{
        text = table.concat(lines, "\n"),
        ok_text = _("Replace"),
        ok_callback = function()
            wrapLater(function()
                local _count, batch = Edit.applyRule(book, rule, keys)
                self:writeBook(book, opts, function()
                    self:recordRule(rule, batch, n < total)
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

--- Applies the target rule to the selected places and keeps the history in step.
-- target is the reverse rule to change back, or (find = new term,
-- replace = other term) to switch terms.
function TermReplace:applyToRecorded(book, entry, batches, target, sel, on_written)
    wrapLater(function()
        local _count, new_batch = Edit.applyRule(book, target, sel)
        self:writeBook(book, defaultOpts(), function()
            local remaining = {}
            for _, b in ipairs(batches or {}) do
                local recs = {}
                for _, r in ipairs(b.recs) do
                    if not (r.key and sel[r.key]) then
                        r.key = nil
                        recs[#recs + 1] = r
                    end
                end
                if #recs > 0 then remaining[#remaining + 1] = { counts = b.counts, recs = recs } end
            end
            on_written(remaining, new_batch)
        end)
    end)
end

--- Finds the places the entry changed and asks what to do with them.
-- mode "back": change them back to entry.find
-- mode "switch": change them to new_term
function TermReplace:withRecordedPlaces(entry, mode, new_term)
    if (entry.replace or "") == "" then
        info(_("This replacement removed the term, so its places can't be found again."))
        return
    end
    local target = mode == "back" and Edit.reverse(entry) or {
        find = entry.replace, replace = new_term,
        whole_word = entry.whole_word, case_sensitive = entry.case_sensitive,
    }
    local batches = entry.id and self:getHistory(entry.id)

    local function done(remaining, new_batch)
        if mode == "back" then
            if #remaining == 0 then
                self:removeEntry(entry)
            else
                self:setHistory(entry.id, remaining)
            end
        else
            -- the entry now reads find → new_term, with the new places
            local glossary = self:getGlossary()
            for _, g in ipairs(glossary) do
                if (entry.id and g.id == entry.id) or (not entry.id and sameRule(g, entry)) then
                    g.replace = new_term
                    g.id = g.id or newId()
                    entry.id = g.id
                end
            end
            self:saveGlossary(glossary)
            local list = remaining
            if #new_batch.recs > 0 then table.insert(list, new_batch) end
            self:setHistory(entry.id, list)
        end
    end

    local title = mode == "back" and _("Change back (%1 of %2)") or _("Change term (%1 of %2)")
    local apply_text = mode == "back" and _("Change back selected (%1)") or _("Change selected (%1)")

    Trapper:wrap(function()
        local book = self:readBook()
        if not book then return end

        local function openPicker(preselected)
            local occs = Edit.scan(book, Edit.reverse(entry), { snippets = true })
            Trapper:clear()
            if #occs == 0 then
                info(T(_("“%1” doesn't appear in this book any more."), entry.replace))
                return
            end
            Picker.show{
                title = title,
                apply_text = apply_text,
                occurrences = occs,
                preselected = preselected,
                on_done = function(sel)
                    self:applyToRecorded(book, entry, batches, target, sel, done)
                end,
            }
        end

        if not batches or #batches == 0 then
            Trapper:clear()
            UIManager:show(InfoMessage:new{
                text = _("This replacement was made by an older version of Term replace, which didn't remember the exact places. Choose them in the list that follows."),
                dismiss_callback = function()
                    Trapper:wrap(function() openPicker(nil) end)
                end,
            })
            return
        end

        local keys, matched, unmatched = Edit.matchRecords(book, entry, batches)
        Trapper:clear()
        if matched == 0 then
            UIManager:show(InfoMessage:new{
                text = _("The places couldn't be found automatically, because the text around them changed. Choose them in the list that follows."),
                dismiss_callback = function()
                    Trapper:wrap(function() openPicker(nil) end)
                end,
            })
            return
        end
        local text
        if mode == "back" then
            text = T(_("Change %1 back to “%2”?"), placesText(matched), entry.find)
        else
            text = T(_("Change %1 from “%2” to “%3”?"), placesText(matched), entry.replace, new_term)
        end
        if unmatched > 0 then
            text = text .. "\n\n" .. T(N_(
                "1 place couldn't be found automatically, because the text around it changed.",
                "%1 places couldn't be found automatically, because the text around them changed.",
                unmatched), unmatched)
        end
        UIManager:show(MultiConfirmBox:new{
            text = text,
            choice1_text = _("Choose places"),
            choice1_callback = function()
                Trapper:wrap(function() openPicker(keys) end)
            end,
            choice2_text = mode == "back" and _("Change back") or _("Change"),
            choice2_callback = function()
                self:applyToRecorded(book, entry, batches, target, keys, done)
            end,
        })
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
                        self:withRecordedPlaces(entry, "switch", term)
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
    local rules, skipped = {}, 0
    for _, g in ipairs(self:getGlossary()) do
        if g.partial then skipped = skipped + 1 else rules[#rules + 1] = g end
    end
    local skipped_note = skipped > 0 and T(N_(
        "1 entry that changed only some places was skipped. Re-apply it on its own to choose its places.",
        "%1 entries that changed only some places were skipped. Re-apply them one by one to choose their places.",
        skipped), skipped) or nil
    if #rules == 0 then
        info(skipped_note or _("The glossary is empty."))
        return
    end
    Trapper:wrap(function()
        local book = self:readBook()
        if not book then return end
        local counts, batches, total = {}, {}, 0
        for i, r in ipairs(rules) do
            counts[i], batches[i] = Edit.applyRule(book, r)
            total = total + counts[i]
        end
        Trapper:clear()
        if total == 0 then
            info(_("Nothing to change: every term in the glossary has already been replaced in this book.")
                .. (skipped_note and ("\n\n" .. skipped_note) or ""))
            return
        end
        local lines = { T(_("Apply the glossary to this book? This changes %1."), placesText(total)), "" }
        for i, r in ipairs(rules) do
            if counts[i] > 0 then
                table.insert(lines, T("%1: %2", ruleLabel(r), placesText(counts[i])))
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
                    self:writeBook(book, defaultOpts(), function()
                        for i, r in ipairs(rules) do
                            if counts[i] > 0 then self:recordRule(r, batches[i]) end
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
    local function btn(text, fn)
        return {
            text = text,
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
                btn(_("Change back"), function() self:withRecordedPlaces(entry, "back") end),
                btn(_("Re-apply"), function() self:reapply(entry) end),
            },
            {
                btn(_("Use another term…"), function() self:askNewTerm(entry) end),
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
        text = _("Put the backed-up original book back? Every replacement made since the backup is undone, and the glossary is cleared."),
        ok_text = _("Restore"),
        ok_callback = function()
            local old_hash_dir = self:currentHashSidecarDir()
            local ok, err = Edit.copyFile(Edit.backupPath(file), file)
            if not ok then
                showError(_("Couldn't restore the book."), err)
                return
            end
            for _, g in ipairs(self:getGlossary()) do
                if g.id then self:setHistory(g.id, nil) end
            end
            self:saveGlossary({})
            self:rememberHashSidecarMove(file, old_hash_dir)
            self:reload()
        end,
    })
end

return TermReplace
