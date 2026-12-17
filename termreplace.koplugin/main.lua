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
local MultiInputDialog = require("ui/widget/multiinputdialog")
local UIManager = require("ui/uimanager")
local WidgetContainer = require("ui/widget/container/widgetcontainer")
local lfs = require("libs/libkoreader-lfs")
local logger = require("logger")
local util = require("util")
local _ = require("gettext")
local T = require("ffi/util").template

local Edit = require("termreplace_epubedit")

local GLOSSARY_KEY = "termreplace_glossary"
local BACKUP_KEY = "termreplace_backup" -- global, default off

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
-- Glossary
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
    return a.find == b.find
        and (a.case_sensitive ~= false) == (b.case_sensitive ~= false)
        and (a.whole_word ~= false) == (b.whole_word ~= false)
end

local function ruleLabel(rule)
    return T("%1 → %2", rule.find, rule.replace)
end

-- ---------------------------------------------------------------------------
-- Dialogs
-- ---------------------------------------------------------------------------

function TermReplace:showReplaceDialog(find_text, replace_text)
    local dialog, whole_word_check, case_check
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
                            UIManager:show(InfoMessage:new{ text = _("Enter the term to find.") })
                            return
                        end
                        if find == replace then
                            UIManager:show(InfoMessage:new{ text = _("The new term is the same as the old one.") })
                            return
                        end
                        UIManager:close(dialog)
                        self:previewAndApply({
                            {
                                find = find,
                                replace = replace,
                                whole_word = whole_word_check.checked,
                                case_sensitive = case_check.checked,
                            },
                        }, { record = true })
                    end,
                },
            },
        },
    }
    whole_word_check = CheckButton:new{
        text = _("Whole word only"),
        checked = true,
        parent = dialog,
    }
    case_check = CheckButton:new{
        text = _("Match case"),
        checked = true,
        parent = dialog,
    }
    dialog:addWidget(whole_word_check)
    dialog:addWidget(case_check)
    UIManager:show(dialog)
    dialog:onShowKeyboard()
end

local function showBusy(text)
    local msg = InfoMessage:new{ text = text, dismissable = false }
    UIManager:show(msg)
    UIManager:forceRePaint()
    return msg
end

local function showError(text, err)
    logger.warn("termreplace:", text, err)
    UIManager:show(InfoMessage:new{
        text = err and T("%1\n\n%2", text, tostring(err)) or text,
    })
end

--- Scans the book, shows how many matches were found, and asks before writing.
-- opts.record     add/update the rules in the glossary after applying
-- opts.remove     glossary rules (by identity) to drop after applying (undo)
function TermReplace:previewAndApply(rules, opts)
    local file = self.ui.document.file
    local busy = showBusy(_("Searching the book…"))
    local ok, job, err = pcall(Edit.prepare, file, rules)
    UIManager:close(busy)
    if not ok then
        err, job = job, nil
    end
    if not job then
        showError(_("Could not read the book."), err)
        return
    end
    if job.total == 0 then
        UIManager:show(InfoMessage:new{
            text = #rules == 1 and T(_("No matches for “%1”."), rules[1].find) or _("No matches found."),
        })
        -- an undo with nothing left to undo should still clean the glossary
        if opts.remove then
            self:updateGlossary(rules, opts)
        end
        return
    end

    local lines = {}
    if #rules == 1 then
        table.insert(lines, T(_("Replace “%1” with “%2”?"), rules[1].find, rules[1].replace))
    else
        table.insert(lines, _("Apply these replacements?"))
        for i, rule in ipairs(rules) do
            table.insert(lines, T(_("%1 (%2 matches)"), ruleLabel(rule), job.per_rule[i].count))
        end
    end
    table.insert(lines, "")
    table.insert(lines, T(_("%1 matches in %2 files."), job.total, job.files))
    for i, rule in ipairs(rules) do
        local existing = job.per_rule[i].existing
        if existing > 0 and job.per_rule[i].count > 0 then
            table.insert(lines, "")
            table.insert(lines, T(_("Note: “%1” already appears %2 times. Undoing this later will also change those."),
                rule.replace, existing))
        end
    end
    if not G_reader_settings:isTrue(BACKUP_KEY) and not Edit.fileExists(Edit.backupPath(file)) then
        table.insert(lines, "")
        table.insert(lines, _("The book file is edited in place (backup is off)."))
    end

    UIManager:show(ConfirmBox:new{
        text = table.concat(lines, "\n"),
        ok_text = _("Replace"),
        ok_callback = function()
            -- let the confirm box close before the long write
            UIManager:nextTick(function()
                self:apply(job, rules, opts)
            end)
        end,
    })
end

function TermReplace:updateGlossary(rules, opts)
    local glossary = self:getGlossary()
    if opts.remove then
        for _, removed in ipairs(opts.remove) do
            for i = #glossary, 1, -1 do
                if sameRule(glossary[i], removed) and glossary[i].replace == removed.replace then
                    table.remove(glossary, i)
                end
            end
        end
    end
    if opts.record then
        for _, rule in ipairs(rules) do
            local entry = {
                find = rule.find,
                replace = rule.replace,
                whole_word = rule.whole_word ~= false,
                case_sensitive = rule.case_sensitive ~= false,
            }
            local replaced = false
            for i, existing in ipairs(glossary) do
                if sameRule(existing, entry) then
                    glossary[i] = entry
                    replaced = true
                    break
                end
            end
            if not replaced then table.insert(glossary, entry) end
        end
    end
    self:saveGlossary(glossary)
end

function TermReplace:apply(job, rules, opts)
    local file = self.ui.document.file
    local busy = showBusy(T(_("Rewriting the book…\n%1 matches in %2 files"), job.total, job.files))

    if G_reader_settings:isTrue(BACKUP_KEY) then
        local ok, err = Edit.backupOnce(file)
        if not ok then
            UIManager:close(busy)
            showError(_("Could not back up the book. Nothing was changed."), err)
            return
        end
    end

    local old_hash_dir = self:currentHashSidecarDir()
    local pok, ok, err = pcall(Edit.commit, job, file)
    UIManager:close(busy)
    if not pok then ok, err = false, ok end
    if not ok then
        showError(_("Could not write the book. The original file was left unchanged."), err)
        return
    end

    self:updateGlossary(rules, opts)
    self:rememberHashSidecarMove(file, old_hash_dir)
    self:reload()
end

-- ---------------------------------------------------------------------------
-- Reload and sidecar handling
-- ---------------------------------------------------------------------------

function TermReplace:reload()
    -- Must go through ReaderUI:reloadDocument (SimpleUI patches it on the
    -- instance so a reload doesn't look like the user closing the book).
    -- crengine's cache is keyed on the file, but drop it explicitly in case a
    -- same-length replacement keeps the file size identical.
    if self.ui.document.invalidateCacheFile then
        pcall(self.ui.document.invalidateCacheFile, self.ui.document)
    end
    self.ui:reloadDocument()
end

-- With "Book metadata location: hash", sidecars are found by a partial MD5 of
-- the file, which changes when the book is rewritten. Keep progress, highlights
-- and the glossary by copying the sidecar to the new hash location.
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

function TermReplace:closeMenu()
    self.ui:handleEvent(Event:new("CloseReaderMenu"))
end

function TermReplace:showRuleActions(index)
    local glossary = self:getGlossary()
    local rule = glossary[index]
    if not rule then return end
    local dialog
    dialog = ButtonDialog:new{
        title = ruleLabel(rule),
        buttons = {
            {
                {
                    text = _("Undo in book"),
                    callback = function()
                        UIManager:close(dialog)
                        self:closeMenu()
                        self:previewAndApply({
                            {
                                find = rule.replace,
                                replace = rule.find,
                                whole_word = rule.whole_word,
                                case_sensitive = rule.case_sensitive,
                            },
                        }, { remove = { rule } })
                    end,
                },
                {
                    text = _("Re-apply"),
                    callback = function()
                        UIManager:close(dialog)
                        self:closeMenu()
                        self:previewAndApply({ rule }, {})
                    end,
                },
            },
            {
                {
                    text = _("Edit"),
                    callback = function()
                        UIManager:close(dialog)
                        self:closeMenu()
                        -- the book already contains rule.replace; replace that
                        self:showReplaceDialog(rule.replace, rule.find)
                    end,
                },
                {
                    text = _("Forget"),
                    callback = function()
                        UIManager:close(dialog)
                        local g = self:getGlossary()
                        table.remove(g, index)
                        self:saveGlossary(g)
                        self:closeMenu()
                        UIManager:show(InfoMessage:new{
                            text = _("Removed from the glossary. The book text was not changed."),
                            timeout = 3,
                        })
                    end,
                },
            },
        },
    }
    UIManager:show(dialog)
end

function TermReplace:genGlossaryMenu()
    local items = {}
    for i, rule in ipairs(self:getGlossary()) do
        table.insert(items, {
            text = ruleLabel(rule),
            keep_menu_open = true,
            callback = function()
                self:showRuleActions(i)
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
                        self:previewAndApply(self:getGlossary(), {})
                    end,
                    separator = true,
                },
                {
                    text = _("Keep backup of original (.orig)"),
                    help_text = _("Before the first edit of a book, copy it to <book>.epub.orig. Uses as much storage as the book."),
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
        text = _("Replace the book with the backed-up original? All replacements are lost and the glossary is cleared."),
        ok_text = _("Restore"),
        ok_callback = function()
            local old_hash_dir = self:currentHashSidecarDir()
            local ok, err = Edit.copyFile(Edit.backupPath(file), file)
            if not ok then
                showError(_("Could not restore the book."), err)
                return
            end
            self:saveGlossary({})
            self:rememberHashSidecarMove(file, old_hash_dir)
            self:reload()
        end,
    })
end

return TermReplace
