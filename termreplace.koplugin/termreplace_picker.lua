--[[--
Full-screen list of the places where a term appears, each with its sentence,
to choose which ones to change.

* Tap a place to tick or untick it.
* Long-press a place to give every place between the last tapped one and this
  one the same state as the last tapped one (a quick range).
* The menu button (top left) has Select all / none / invert / range and the
  button that applies the choice.

@module termreplace_picker
]]

local ButtonDialog = require("ui/widget/buttondialog")
local InfoMessage = require("ui/widget/infomessage")
local Menu = require("ui/widget/menu")
local UIManager = require("ui/uimanager")
local _ = require("gettext")
local T = require("ffi/util").template

local Picker = {}

local CHECKED, UNCHECKED = "✓ ", "□ "

-- Rows are places, or the distinct texts a term with * matched.

--- Shows the picker.
-- args.title        template, %1 = selected count, %2 = total (e.g. "Choose places (%1 of %2)")
-- args.occurrences  { { key, text, label } } from termreplace_epubedit.scan
-- args.preselected  set of occurrence keys ticked at start (nil = none)
-- args.apply_text   template for the apply button, %1 = selected count
-- args.on_done(selected_keys_set, count)
-- args.on_cancel()  optional
function Picker.show(args)
    local occs = args.occurrences
    local sel, count = {}, 0
    for i, o in ipairs(occs) do
        if args.preselected and args.preselected[o.key] then
            sel[i] = true
            count = count + 1
        end
    end

    local menu
    local finished = false
    local last_tapped
    local range_step, range_from -- "first" / "last" while picking a range

    local items = {}
    for i, o in ipairs(occs) do
        items[i] = { idx = i, mandatory = o.label }
    end
    local function setText(i)
        items[i].text = (sel[i] and CHECKED or UNCHECKED) .. occs[i].text
    end
    for i = 1, #occs do setText(i) end

    local function setSel(i, value)
        if (sel[i] or false) ~= value then
            sel[i] = value or nil
            count = count + (value and 1 or -1)
            setText(i)
        end
    end

    local function refresh()
        -- same item table, texts updated in place: keep the current page
        menu:switchItemTable(T(args.title, count, #occs), nil, -1)
    end

    local function setAll(fn)
        for i = 1, #occs do setSel(i, fn(i)) end
        refresh()
    end

    local function setRange(a, b, value)
        if a > b then a, b = b, a end
        for i = a, b do setSel(i, value) end
        refresh()
    end

    local function finish()
        finished = true
        UIManager:close(menu)
        local keys = {}
        for i in pairs(sel) do keys[occs[i].key] = true end
        args.on_done(keys, count)
    end

    local function toast(text)
        UIManager:show(InfoMessage:new{ text = text, timeout = 2 })
    end

    local function showActions()
        local dialog
        local function btn(text, fn, enabled)
            return {
                text = text,
                enabled = enabled ~= false,
                callback = function()
                    UIManager:close(dialog)
                    fn()
                end,
            }
        end
        dialog = ButtonDialog:new{
            title = T(args.title, count, #occs),
            buttons = {
                {
                    btn(_("Select all"), function() setAll(function() return true end) end),
                    btn(_("Select none"), function() setAll(function() return false end) end),
                },
                {
                    btn(_("Invert selection"), function() setAll(function(i) return not sel[i] end) end),
                    btn(_("Select range…"), function()
                        range_step = "first"
                        toast(_("Tap the first place of the range."))
                    end),
                },
                {
                    btn(T(args.apply_text, count), finish, count > 0),
                },
                {
                    btn(_("Back to the list"), function() end),
                },
            },
        }
        UIManager:show(dialog)
    end

    menu = Menu:new{
        title = T(args.title, count, #occs),
        item_table = items,
        covers_fullscreen = true,
        is_borderless = true,
        is_popout = false,
        title_bar_fm_style = true,
        title_bar_left_icon = "appbar.menu",
        multilines_forced = true,
        items_per_page = 6,
        onLeftButtonTap = function()
            showActions()
        end,
        onMenuSelect = function(_menu, item)
            local i = item.idx
            if range_step == "first" then
                range_from, range_step = i, "last"
                toast(_("Now tap the last place of the range."))
                return true
            elseif range_step == "last" then
                range_step = nil
                setRange(range_from, i, true)
                last_tapped = i
                return true
            end
            setSel(i, not sel[i])
            last_tapped = i
            refresh()
            return true
        end,
        onMenuHold = function(_menu, item)
            if last_tapped then
                setRange(last_tapped, item.idx, sel[last_tapped] or false)
            else
                toast(_("Tap a place first, then long-press another to tick or untick everything in between."))
            end
            return true
        end,
        close_callback = function()
            if not finished and args.on_cancel then args.on_cancel() end
        end,
    }
    UIManager:show(menu)
    return menu
end

return Picker
