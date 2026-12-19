--[[--
KOReader Zhuyin keyboard (standard Dachen layout) with touch candidate selection and whole-sentence conversion.

Layout (top to bottom):
  candidate row  [<] [ Zhuyin strip ] [cand 1] [cand 2] [cand 3] [cand 4] [cand 5] [>]
                 strip:      while typing = the whole typed Zhuyin (syllables separated by spaces, a
                             half-typed syllable appended at the end); while selecting = the Zhuyin
                             not confirmed yet
                 candidates: while selecting, the candidates of the current word, confirmed by touch;
                             blank while typing, where the rightmost cell is "Convert"
  Zhuyin rows    Dachen layout; the small label at the top right of each key is what a swipe up types
                 (digit / punctuation)
  bottom row     symbols  globe  ,  .  Space (first tone)  Left  Right  Backspace  Enter

Operation (type a whole string first, then confirm word by word from left to right; e-ink redraws
are kept to a minimum):
  * Typing: type initial / medial / final symbols; a tone key (ˇ ˋ ˊ ˙) or Space (first tone) ends a
    syllable. Nothing is decoded. The typed Zhuyin is shown as one string in the strip at the left of
    the candidate row, the candidate cells stay blank and the rightmost one is "Convert". The text box
    is not touched (a setting can echo the typed Zhuyin there as well).
  * Converting: after a pause of about 0.6 s (configurable or off; never while a syllable is half
    typed), or with Space (when no symbols are pending), or with the Convert button, the whole string
    is converted into a sentence at once and the current word is marked with 【 】. The candidate
    row shows the candidates for that word. Enter converts and commits the
    best sentence directly.
  * Selecting: tap a candidate to confirm it and jump to the next word; Space or Right accepts the
    current word; Left or Backspace goes back one word (on the first word, Backspace returns to
    typing); the sentence is committed after the last word is confirmed. Enter accepts the best path
    for the rest and commits.
  * Backspace while typing removes pending symbols first, then whole syllables; Left / Right confirm
    first and then move the cursor.

The plugin's main.lua registers this module as a keyboard layout; the dictionary zhuyin-lite.zyb goes
into <KOReader data directory>/zhuyin/ (see README.md).
--]]--

local logger = require("logger")
local util = require("util")
local _ = require("gettext")
local VirtualKeyboard = require("ui/widget/virtualkeyboard")

-- Reuse the special keys of the built-in English keyboard (backspace, symbols, globe, arrows, Enter) instead of hard-coding private icon characters
local en = dofile("frontend/ui/data/keyboardlayouts/en_keyboard.lua")
local en_backspace = en.keys[4][#en.keys[4]]
local en_sym = en.keys[5][1]
local en_globe = en.keys[5][2]
local en_left = en.keys[5][5]
local en_right = en.keys[5][6]
local en_enter = en.keys[5][7]

local zyb = require("zyb")
local ZI = require("zhuyin_ime")

-- Folder of this plugin (bench_cases.tsv for the benchmark lives here)
local PLUGIN_DIR = (debug.getinfo(1, "S").source or ""):match("^@(.*)/[^/]*$") or "."

local SETTING_NAME = "keyboard_chinese_zhuyin_settings"
local settings = G_reader_settings:readSetting(SETTING_NAME, { show_time = false, key_highlight = false, auto_delay = 0.6, inline_echo = false })

local PAGE = 5 -- candidates per page

-- Seconds of pause before converting automatically; 0 = off. Settings written by older versions have no such field and get the default 0.6 s.
local function get_auto_delay()
    local d = settings.auto_delay
    if d == nil then return 0.6 end
    return tonumber(d) or 0
end

-- Standard Dachen: position -> Zhuyin symbol (same as the reference key map; test_layout.lua verifies it)
local DACHEN = {
    { "ㄅ", "ㄉ", "ˇ", "ˋ", "ㄓ", "ˊ", "˙", "ㄚ", "ㄞ", "ㄢ", "ㄦ" }, -- 1234567890-
    { "ㄆ", "ㄊ", "ㄍ", "ㄐ", "ㄔ", "ㄗ", "ㄧ", "ㄛ", "ㄟ", "ㄣ" }, -- qwertyuiop
    { "ㄇ", "ㄋ", "ㄎ", "ㄑ", "ㄕ", "ㄘ", "ㄨ", "ㄜ", "ㄠ", "ㄤ" }, -- asdfghjkl;
    { "ㄈ", "ㄌ", "ㄏ", "ㄒ", "ㄖ", "ㄙ", "ㄩ", "ㄝ", "ㄡ", "ㄥ" }, -- zxcvbnm,./
}
-- Symbols: swipe up, or switch to the symbol layer with the symbol key
local SYMBOLS = {
    { "1", "2", "3", "4", "5", "6", "7", "8", "9", "0", "-" },
    { "，", "。", "、", "？", "！", "：", "；", "…", "～", "·" },
    { "（", "）", "「", "」", "『", "』", "《", "》", "〈", "〉" },
    { "@", "#", "%", "&", "+", "=", "/", "*", "_", "$" },
}

-- KOReader uses the key count of the first row as the width unit; the width weights of every row must sum to it.
-- Here the relative weights of each row are converted into KEYS[i][j].width.
local function finalize_row(row, weights, units)
    local sum = 0
    for _, w in ipairs(weights) do sum = sum + w end
    for j, key in ipairs(row) do key.width = weights[j] * units / sum end
    return row
end

local BAR_KEYS = PAGE + 3 -- [<] + strip + 5 candidates + [>]
local STRIP = 2 -- the strip is key 2; candidates are keys 3 to 7; [>] is key 8
local STRIP_SCALE = 0.7 -- strip font size = candidate font size x 0.7 (the candidate font size is unchanged)
local STRIP_MAX_CHARS = 22 -- most characters shown in the strip (when longer, keep the end most relevant to the current action)

local function build_keys()
    local keys = {}
    -- Row 1: candidate row = [<] + strip + 5 candidates + [>]. Key labels and tap actions are updated at run time by bind() / update_bar().
    local bar, bar_w = {}, {}
    bar[1], bar_w[1] = { "‹", "‹", "‹", "‹", bold = true }, 0.6
    bar[STRIP], bar_w[STRIP] = { " ", " ", " ", " " }, 3.4 -- strip: wider, not bold
    for i = 1, PAGE do
        bar[STRIP + i], bar_w[STRIP + i] = { " ", " ", " ", " ", bold = true }, 1.4
    end
    bar[BAR_KEYS], bar_w[BAR_KEYS] = { "›", "›", "›", "›", bold = true }, 0.6
    keys[1] = finalize_row(bar, bar_w, BAR_KEYS)
    -- Rows 2-5: Dachen Zhuyin
    for r = 1, 4 do
        local row, w = {}, {}
        for c = 1, #DACHEN[r] do
            local z, s = DACHEN[r][c], SYMBOLS[r][c]
            -- Column order as in the built-in keyboards: { Shift + normal, normal, Shift + symbol, symbol }; the small label of the normal layer + swipe up = symbol
            local normal = { z, alt_label = s, north = s }
            row[c] = { normal, normal, s, s }
            w[c] = 1.0
        end
        keys[1 + r] = finalize_row(row, w, BAR_KEYS)
    end
    -- Row 6: function row
    local space = { " ", alt_label = "一聲" }
    local bottom = {
        en_sym,
        en_globe,
        { "，", "，", "，", "，" },
        { "。", "。", "。", "。" },
        { space, space, space, space, label = "空格" },
        en_left,
        en_right,
        en_backspace,
        en_enter,
    }
    keys[6] = finalize_row(bottom, { 1, 1, 1, 1, 2, 1, 1, 1.5, 1.5 }, BAR_KEYS)
    return keys
end

local keyboard = {
    min_layer = 2, -- no Shift: only the "normal" and "symbol" layers are used
    max_layer = 4,
    shiftmode_keys = {},
    symbolmode_keys = en.symbolmode_keys,
    utf8mode_keys = en.utf8mode_keys,
    keys = build_keys(),
    dachen = DACHEN, -- for test_layout.lua to verify
    bar_row = 1,
}

-- ===== IME (created lazily so that a missing dictionary does not prevent the keyboard from loading) =====
local ime, ime_failed
local bar = { kb = nil, keys = nil, sig = nil } -- the VirtualKeyboard currently bound, the keys of its candidate row, and the signature of the state last drawn

local function get_artifact_path()
    if settings.artifact and settings.artifact ~= "" then return settings.artifact end
    local DataStorage = require("datastorage")
    return DataStorage:getDataDir() .. "/zhuyin/zhuyin-lite.zyb"
end

local update_bar -- declared first; get_ime needs it

local function get_ime()
    if ime then return ime end
    if ime_failed then return nil end
    local path = get_artifact_path()
    local art, err = zyb.open(path)
    if not art then
        ime_failed = true
        logger.warn("zhuyin: cannot open", path, err)
        local UIManager = require("ui/uimanager")
        local InfoMessage = require("ui/widget/infomessage")
        UIManager:show(InfoMessage:new { text = _("Zhuyin dictionary not found:") .. "\n" .. path })
        return nil
    end
    logger.info(string.format("zhuyin: opened %s (%d bytes, %d words, %d bigrams)", path, art.size, art.n_words, art.n_pairs))
    ime = ZI.new {
        art = art,
        logger = logger,
        page_size = PAGE,
        show_time = function() return settings.show_time end,
        auto_delay = get_auto_delay,
        inline_echo = function() return settings.inline_echo end,
        schedule = function(fn, secs)
            require("ui/uimanager"):scheduleIn(secs, fn)
            return fn -- UIManager identifies a scheduled call by the function itself, so cancel needs the same function
        end,
        cancel = function(fn) require("ui/uimanager"):unschedule(fn) end,
        clock = function() return require("ui/time").to_ms(require("ui/time").now()) end,
    }
    return ime
end

-- Text box adapter. replace(n, s) deletes n characters and inserts s within ONE layout pass,
-- instead of character-by-character delChar / addChars (each of which relays the text out and requests a redraw).
local function host_for(inputbox)
    local function raw(name, ...)
        local f = inputbox[name]
        if type(f) == "table" and f.raw_method_call then return f:raw_method_call(...) end
        return f(inputbox, ...)
    end
    local function can_edit_directly()
        return type(inputbox.charlist) == "table" and type(inputbox.charpos) == "number"
            and type(inputbox.initTextBox) == "function"
    end
    return {
        add = function(s) raw("addChars", s) end,
        del = function() raw("delChar") end,
        replace = function(n, s)
            if n == 0 then
                if s ~= "" then raw("addChars", s) end
                return
            end
            if not can_edit_directly() then
                for _ = 1, n do raw("delChar") end
                if s ~= "" then raw("addChars", s) end
                return
            end
            if inputbox.readonly or (inputbox.isTextEditable and not inputbox:isTextEditable(true)) then return end
            for _ = 1, n do
                if inputbox.charpos > 1 then
                    inputbox.charpos = inputbox.charpos - 1
                    table.remove(inputbox.charlist, inputbox.charpos)
                end
            end
            if s ~= "" then
                local added = util.splitToChars(s)
                for i = #added, 1, -1 do table.insert(inputbox.charlist, inputbox.charpos, added[i]) end
                inputbox.charpos = inputbox.charpos + #added
            end
            inputbox.is_text_edited = true
            inputbox:initTextBox(nil, true)
        end,
    }
end

-- ===== candidate row (touch) =====

-- Replaces the text of one key (shrinks the font when the text is too long, as VirtualKey does)
-- align_left: lay the text out from the left edge of the key (not centered) so it only grows to the right and the left side does not move; on e-ink a centered text would shift and leave ghosting
local function set_label(vk, text, bold, scale, align_left)
    local cc = vk[1] and vk[1][1]
    if not cc then return false end
    if vk.label == text then return false end -- text unchanged: leave it alone, no redraw needed
    local TextWidget = require("ui/widget/textwidget")
    local Font = require("ui/font")
    local Size = require("ui/size")
    local size = G_reader_settings:readSetting("keyboard_key_font_size", 22)
    if scale then size = math.max(8, math.floor(size * scale)) end
    local max_w = vk.width - 2 * vk.bordersize - 2 * Size.padding.small
    local left_pad = Size.padding.default
    if align_left then max_w = max_w - left_pad end
    local widget
    while true do
        widget = TextWidget:new { text = text, face = Font:getFace("infont", size), bold = bold ~= false }
        if widget:getWidth() <= max_w or size <= 8 then break end
        widget:free()
        size = size - 1
    end
    local old = cc[1]
    if align_left and cc.dimen then
        local LeftContainer = require("ui/widget/container/leftcontainer")
        local HorizontalGroup = require("ui/widget/horizontalgroup")
        local HorizontalSpan = require("ui/widget/horizontalspan")
        local Geom = require("ui/geometry")
        cc[1] = LeftContainer:new {
            dimen = Geom:new { w = cc.dimen.w, h = cc.dimen.h },
            HorizontalGroup:new { HorizontalSpan:new { width = left_pad }, widget },
        }
    else
        cc[1] = widget
    end
    if old and old.free then old:free() end
    vk.label = text
    return true
end

-- Redraws only the keys whose text changed (the bounding rectangle of them), not the whole row. Every e-ink update is expensive; the smaller the region the faster.
local function refresh_keys(changed)
    local kb = bar.kb
    if not kb or #changed == 0 then return end
    local x1, y1, x2, y2
    for _, vk in ipairs(changed) do
        local d = vk[1] and vk[1].dimen
        if not d then return end -- never painted yet: it is drawn with the keyboard as a whole
        x1 = math.min(x1 or d.x, d.x); y1 = math.min(y1 or d.y, d.y)
        x2 = math.max(x2 or (d.x + d.w), d.x + d.w); y2 = math.max(y2 or (d.y + d.h), d.y + d.h)
    end
    local ok, err = pcall(function()
        local UIManager = require("ui/uimanager")
        local Geom = require("ui/geometry")
        UIManager:setDirty(kb, "ui", Geom:new { x = x1, y = y1, w = x2 - x1, h = y2 - y1 })
    end)
    if not ok then logger.warn("zhuyin: bar refresh failed", err) end
end

local function noop() end

local function set_key(vk, text, callback, changed, bold, scale, align_left)
    if not vk then return end
    if set_label(vk, text, bold, scale, align_left) then changed[#changed + 1] = vk end
    vk.callback = callback or noop
    vk.hold_callback, vk.swipe_callback = nil, nil
end

-- Truncates a too long strip: keep the end (the newest input) while typing, the beginning (the current word) while selecting
local function fit_strip(text, keep_tail)
    local chars = ZI.chars_of(text)
    if #chars <= STRIP_MAX_CHARS then return text end
    local t = {}
    if keep_tail then
        for i = #chars - STRIP_MAX_CHARS + 2, #chars do t[#t + 1] = chars[i] end
        return "…" .. table.concat(t)
    end
    for i = 1, STRIP_MAX_CHARS - 1 do t[#t + 1] = chars[i] end
    return table.concat(t) .. "…"
end

-- Updates the candidate row from the IME state. Nothing is touched if the content equals the last one (saves e-ink redraws). force = redraw after the keys were rebuilt.
--   strip (cell 2): while typing = the whole typed Zhuyin; while selecting = the Zhuyin not confirmed yet. It always takes only this cell, so the candidate cells are never occupied.
--   typing:    the 5 candidate cells stay blank, the rightmost is "Convert"
--   selecting: the 5 candidate cells are the candidates of the current word, one tap confirms; [<] [>] turn pages
update_bar = function(m, force)
    m = m or ime
    local keys = bar.keys
    if not m or not keys then return end
    local st = m:bar_state()
    if not force and bar.sig == st.signature then return end
    bar.sig = st.signature
    local function inputbox_host() return bar.kb and bar.kb.inputbox and host_for(bar.kb.inputbox) end
    local changed = {}
    set_key(keys[STRIP], st.strip ~= "" and fit_strip(st.strip, st.mode == "typing") or " ", nil, changed, false, STRIP_SCALE, true)
    for i = 1, PAGE do
        local vk, entry = keys[STRIP + i], st.chips[i]
        if st.mode == "selecting" and entry then
            local index = entry.index
            set_key(vk, entry.item.text, function()
                local h = inputbox_host()
                if h then m:choose(h, index) end
            end, changed)
        elseif st.mode == "typing" and st.can_convert and i == PAGE then
            set_key(vk, _("Convert"), function()
                local h = inputbox_host()
                if h then m:convert(h) end
            end, changed)
        else
            set_key(vk, " ", nil, changed)
        end
    end
    set_key(keys[1], st.has_prev and "‹" or " ", function() m:page_prev() end, changed)
    set_key(keys[BAR_KEYS], st.has_next and "›" or " ", function() m:page_next() end, changed)
    refresh_keys(changed)
end

-- By default KOReader "inverts then restores" every key it taps, forcing one e-ink redraw for each, before running the key action.
-- For candidate row keys, which change their text as soon as they are tapped, a highlight is pointless, so it is always off; for the Zhuyin keys it follows the setting (off by default: the echo in the text box is the feedback).
local function apply_key_highlight(kb)
    for r, row in ipairs(kb.layout or {}) do
        for _, vk in ipairs(row) do
            if r == keyboard.bar_row then
                vk.flash_keyboard = false
            elseif not settings.key_highlight then
                vk.flash_keyboard = false
            end -- when enabled, keep KOReader's global setting (flash_keyboard)
        end
    end
end

-- Called after every rebuild of the keys by VirtualKeyboard:addKeys (layer or layout change): connects the candidate row to the IME
local function bind(kb)
    apply_key_highlight(kb)
    bar.kb = kb
    bar.keys = kb.layout and kb.layout[keyboard.bar_row]
    local m = get_ime()
    if m then m.on_change = update_bar end
    update_bar(m, true)
end
keyboard.bind = bind -- exposed for tests

-- Hooked after VirtualKeyboard.addKeys. Loading this file again hooks only once, but always binds to the newest layout.
VirtualKeyboard._zy_keys = keyboard.keys
VirtualKeyboard._zy_bind = bind
if not VirtualKeyboard._zy_hooked then
    VirtualKeyboard._zy_hooked = true
    local orig_addKeys = VirtualKeyboard.addKeys
    VirtualKeyboard.addKeys = function(self, ...)
        local res = orig_addKeys(self, ...)
        if self.KEYS == VirtualKeyboard._zy_keys then VirtualKeyboard._zy_bind(self) end
        return res
    end
end

-- ===== text box adapter =====

local function wrappedAddChars(inputbox, char)
    local m = get_ime()
    if m and m:key(host_for(inputbox), char) then return end
    inputbox.addChars:raw_method_call(char)
end

local function wrappedDelChar(inputbox)
    local m = ime
    if m and m:backspace(host_for(inputbox)) then return end
    inputbox.delChar:raw_method_call()
end

-- Left / Right: while selecting, Right accepts the current word and Left goes back one word; otherwise confirm what was typed first, then move the cursor as usual
local function arrow(name, dir)
    return function(inputbox)
        local m = ime
        if m and m:arrow(host_for(inputbox), dir) then return end
        inputbox[name]:raw_method_call()
    end
end

local function clear_state()
    if ime then ime:clear() end
end

local function make_separate(inputbox)
    return function()
        if ime then ime:commit(host_for(inputbox)) end
    end
end

function keyboard.wrapInputBox(inputbox)
    if inputbox._zy_wrapped ~= nil then return end
    inputbox._zy_wrapped = true
    local separate = make_separate(inputbox)
    local wrappers = {}
    local function wrap(name, new_func, before)
        table.insert(wrappers, util.wrapMethod(inputbox, name, new_func, before))
    end
    wrap("delChar", wrappedDelChar, nil)
    wrap("delToStartOfLine", nil, clear_state)
    wrap("clear", nil, clear_state)
    wrap("upLine", nil, separate)
    wrap("downLine", nil, separate)
    wrap("unfocus", nil, separate)
    wrap("onCloseKeyboard", nil, separate)
    wrap("onTapTextBox", nil, separate)
    wrap("onHoldTextBox", nil, separate)
    wrap("onSwipeTextBox", nil, separate)
    wrap("addChars", wrappedAddChars, nil)
    wrap("leftChar", arrow("leftChar", -1), nil)
    wrap("rightChar", arrow("rightChar", 1), nil)
    return function()
        if inputbox._zy_wrapped then
            separate()
            for _, w in ipairs(wrappers) do w:revert() end
            inputbox._zy_wrapped = nil
            if ime then ime.on_change = nil end
            bar.kb, bar.keys, bar.sig = nil, nil, nil
        end
    end
end

function keyboard:genMenuItems()
    local function flip(key)
        return function()
            settings[key] = not settings[key]
            G_reader_settings:saveSetting(SETTING_NAME, settings)
        end
    end
    return {
        {
            text_func = function()
                local d = get_auto_delay()
                return _("Auto-convert after pause") .. ": " .. (d > 0 and string.format("%.1f s", d) or _("off"))
            end,
            keep_menu_open = true,
            sub_item_table = (function()
                local items = {}
                for _i, d in ipairs({ 0, 0.5, 0.6, 0.7, 1.0 }) do
                    table.insert(items, {
                        text = d > 0 and string.format("%.1f s", d) or _("Off (convert manually)"),
                        radio = true,
                        checked_func = function() return math.abs(get_auto_delay() - d) < 1e-9 end,
                        callback = function()
                            settings.auto_delay = d
                            G_reader_settings:saveSetting(SETTING_NAME, settings)
                        end,
                    })
                end
                return items
            end)(),
        },
        {
            text = _("Also show typed zhuyin in the text box"),
            help_text = _("Off by default: the typed zhuyin is shown in the candidate bar, so the text box is not re-laid-out on every key press."),
            checked_func = function() return settings.inline_echo end,
            callback = function()
                settings.inline_echo = not settings.inline_echo
                G_reader_settings:saveSetting(SETTING_NAME, settings)
            end,
        },
        {
            text = _("Show decode time (ms)"),
            checked_func = function() return settings.show_time end,
            callback = flip("show_time"),
        },
        {
            text = _("Highlight typing keys when tapped"),
            help_text = _("Each highlight costs two extra e-ink refreshes per key press. The candidate bar never highlights."),
            checked_func = function() return settings.key_highlight end,
            callback = function()
                settings.key_highlight = not settings.key_highlight
                G_reader_settings:saveSetting(SETTING_NAME, settings)
                if bar.kb then
                    -- takes effect at once: when enabled, restore the Zhuyin keys to the global setting
                    local global = G_reader_settings:nilOrTrue("flash_keyboard")
                    for r, row in ipairs(bar.kb.layout or {}) do
                        if r ~= keyboard.bar_row then
                            for _, vk in ipairs(row) do vk.flash_keyboard = settings.key_highlight and global or false end
                        end
                    end
                end
            end,
        },
        {
            text = _("Benchmark decode speed"),
            keep_menu_open = true,
            callback = function()
                local UIManager = require("ui/uimanager")
                local InfoMessage = require("ui/widget/infomessage")
                local DataStorage = require("datastorage")
                local dir = DataStorage:getDataDir() .. "/zhuyin"
                local ok, text = pcall(function()
                    local time = require("ui/time")
                    local clock = function() return time.to_ms(time.now()) end
                    local bench = require("zhuyin_bench")
                    -- Memory: the whole of KOReader shares one Lua heap, so measure the difference between the baseline before the test and the state after it
                    collectgarbage(); collectgarbage()
                    local base_kb = collectgarbage("count")
                    local t0 = clock()
                    local art = assert(zyb.open(get_artifact_path()))
                    local open_ms = clock() - t0
                    local r = bench.run(art, PLUGIN_DIR .. "/bench_cases.tsv", clock)
                    local peak_kb = collectgarbage("count")
                    art:close()
                    art = nil -- luacheck: ignore 311 (drop the reference so that the memory can be measured after collection)
                    collectgarbage(); collectgarbage()
                    local after_kb = collectgarbage("count")
                    local Device = require("device")
                    local model = Device.model or "?"
                    local out = bench.format(r, {
                        string.format("open dictionary: %.0f ms", open_ms),
                        string.format("heap baseline %.1f MB; peak during test +%.1f MB; after close +%.1f MB",
                            base_kb / 1024, (peak_kb - base_kb) / 1024, (after_kb - base_kb) / 1024),
                        "device: " .. tostring(model),
                    })
                    local f = io.open(dir .. "/bench_result.txt", "w")
                    if f then f:write(out, "\n"); f:close() end
                    return out
                end)
                logger.info("zhuyin benchmark:", text)
                UIManager:show(InfoMessage:new { text = ok and text or ("Benchmark failed:\n" .. tostring(text)) })
            end,
        },
        {
            text_func = function()
                local m = ime
                if m then
                    return string.format("%s: %.1f MB, %d bigrams", _("Dictionary"), m.art.size / 1048576, m.art.n_pairs)
                end
                return _("Dictionary") .. ": " .. get_artifact_path()
            end,
            keep_menu_open = true,
            callback = function() end,
        },
    }
end

return keyboard
