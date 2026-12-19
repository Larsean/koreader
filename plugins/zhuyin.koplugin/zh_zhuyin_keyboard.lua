--[[--
KOReader 注音鍵盤(標準大千排列),支援觸控選字與整句轉換。

版面(由上而下):
  候選列   [‹] [ 注音條 ] [候選1] [候選2] [候選3] [候選4] [候選5] [›]
           注音條:打字時 = 已輸入的整串注音(音節以空白分隔,打到一半的直接接在最後);選字時 = 還沒確認的注音
           候選格:選字時顯示目前這個詞的候選,觸控確認;打字時空白,最右一格是「轉換」
  注音四列 大千排列;每個注音鍵右上角的小字是「往上滑」可輸入的數字/標點
  最下列   ⌥符號  🌐切換  ，  。  空格(一聲)  ←  →  退格  Enter

操作(先打完一整串,再由左至右逐詞確認;盡量少重繪電子紙):
  * 打字階段:敲聲母/介音/韻母,按聲調鍵(ˇ ˋ ˊ ˙)或空格(一聲)結束一個音節。不解碼;
    已輸入的注音串成一整串顯示在候選列最左邊的「注音條」(音節以空白分隔,打到一半的直接接在最後),
    候選格保持空白、最右邊是「轉換」;輸入框不動(設定裡可改成同時回顯)。
  * 轉換:停頓約 0.6 秒自動轉換(設定可改或關閉;打到一半不會轉),或空格(沒有待輸入符號時)、點「轉換」→ 整串一次轉成句子,用【】標出目前的詞;
    候選列顯示「這個詞」的候選。Enter = 轉換後直接送出最佳句。
  * 選字階段:點候選 = 確認並跳到下一個詞;空格或 → = 接受目前的詞;← 或退格 = 退回上一個詞
    (已在第一個詞時,退格回到打字階段);最後一個詞確認後自動送出。Enter = 接受其餘最佳路徑並送出。
  * 打字階段按退格:先刪待輸入符號,再刪整個音節;←/→ 會先確認再移動游標。

由 zhuyin.koplugin 的 main.lua 註冊成鍵盤配置;詞典 zhuyin-lite.zyb 放在 <KOReader 資料夾>/zhuyin/(見 README.md)。
--]]--

local logger = require("logger")
local util = require("util")
local _ = require("gettext")
local VirtualKeyboard = require("ui/widget/virtualkeyboard")

-- 沿用內建英文鍵盤的特殊鍵(退格、符號、地球、方向、Enter),避免寫死私有圖示字元
local en = dofile("frontend/ui/data/keyboardlayouts/en_keyboard.lua")
local en_backspace = en.keys[4][#en.keys[4]]
local en_sym = en.keys[5][1]
local en_globe = en.keys[5][2]
local en_left = en.keys[5][5]
local en_right = en.keys[5][6]
local en_enter = en.keys[5][7]

local zyb = require("zyb")
local ZI = require("zhuyin_ime")

-- 這個外掛的資料夾(benchmark 用的 bench_cases.tsv 放在這裡)
local PLUGIN_DIR = (debug.getinfo(1, "S").source or ""):match("^@(.*)/[^/]*$") or "."

local SETTING_NAME = "keyboard_chinese_zhuyin_settings"
local settings = G_reader_settings:readSetting(SETTING_NAME, { show_time = false, key_highlight = false, auto_delay = 0.6, inline_echo = false })

local PAGE = 5 -- 候選列一頁幾個

-- 停頓自動轉換的秒數;0 = 關閉。舊版設定檔沒有這個欄位時用預設 0.6 秒。
local function get_auto_delay()
    local d = settings.auto_delay
    if d == nil then return 0.6 end
    return tonumber(d) or 0
end

-- 標準大千:位置 -> 注音符號(與 keymap.py 的 _ROWS 相同;test_layout.lua 會驗證)
local DACHEN = {
    { "ㄅ", "ㄉ", "ˇ", "ˋ", "ㄓ", "ˊ", "˙", "ㄚ", "ㄞ", "ㄢ", "ㄦ" }, -- 1234567890-
    { "ㄆ", "ㄊ", "ㄍ", "ㄐ", "ㄔ", "ㄗ", "ㄧ", "ㄛ", "ㄟ", "ㄣ" }, -- qwertyuiop
    { "ㄇ", "ㄋ", "ㄎ", "ㄑ", "ㄕ", "ㄘ", "ㄨ", "ㄜ", "ㄠ", "ㄤ" }, -- asdfghjkl;
    { "ㄈ", "ㄌ", "ㄏ", "ㄒ", "ㄖ", "ㄙ", "ㄩ", "ㄝ", "ㄡ", "ㄥ" }, -- zxcvbnm,./
}
-- 符號:往上滑,或按 ⌥ 切到符號層
local SYMBOLS = {
    { "1", "2", "3", "4", "5", "6", "7", "8", "9", "0", "-" },
    { "，", "。", "、", "？", "！", "：", "；", "…", "～", "·" },
    { "（", "）", "「", "」", "『", "』", "《", "》", "〈", "〉" },
    { "@", "#", "%", "&", "+", "=", "/", "*", "_", "$" },
}

-- KOReader 以第一列的鍵數當寬度單位,每列的寬度權重總和必須等於它。
-- 這裡把每列的相對權重換算成 KEYS[i][j].width。
local function finalize_row(row, weights, units)
    local sum = 0
    for _, w in ipairs(weights) do sum = sum + w end
    for j, key in ipairs(row) do key.width = weights[j] * units / sum end
    return row
end

local BAR_KEYS = PAGE + 3 -- ‹ + 注音條 + 5 個候選 + ›
local STRIP = 2 -- 注音條是第 2 個鍵;候選是第 3 ~ 7 個;› 是第 8 個
local STRIP_SCALE = 0.7 -- 注音條字級 = 候選字級 × 0.7(候選字大小不變)
local STRIP_MAX_CHARS = 22 -- 注音條最多顯示幾個字元(超過時保留與目前操作最相關的一端)

local function build_keys()
    local keys = {}
    -- 第 1 列:候選列 = ‹ + 注音條 + 5 個候選 + ›。鍵面文字與點擊動作在執行時由 bind()/update_bar() 更新。
    local bar, bar_w = {}, {}
    bar[1], bar_w[1] = { "‹", "‹", "‹", "‹", bold = true }, 0.6
    bar[STRIP], bar_w[STRIP] = { " ", " ", " ", " " }, 3.4 -- 注音條:較寬,不粗體
    for i = 1, PAGE do
        bar[STRIP + i], bar_w[STRIP + i] = { " ", " ", " ", " ", bold = true }, 1.4
    end
    bar[BAR_KEYS], bar_w[BAR_KEYS] = { "›", "›", "›", "›", bold = true }, 0.6
    keys[1] = finalize_row(bar, bar_w, BAR_KEYS)
    -- 第 2~5 列:大千注音
    for r = 1, 4 do
        local row, w = {}, {}
        for c = 1, #DACHEN[r] do
            local z, s = DACHEN[r][c], SYMBOLS[r][c]
            -- 欄位順序同內建鍵盤:{ Shift+一般, 一般, Shift+符號, 符號 };一般層的小字 + 往上滑 = 符號
            local normal = { z, alt_label = s, north = s }
            row[c] = { normal, normal, s, s }
            w[c] = 1.0
        end
        keys[1 + r] = finalize_row(row, w, BAR_KEYS)
    end
    -- 第 6 列:功能列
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
    min_layer = 2, -- 沒有 Shift:只用「一般」與「符號」兩層
    max_layer = 4,
    shiftmode_keys = {},
    symbolmode_keys = en.symbolmode_keys,
    utf8mode_keys = en.utf8mode_keys,
    keys = build_keys(),
    dachen = DACHEN, -- 供 test_layout.lua 驗證
    bar_row = 1,
}

-- ===== 輸入法(延遲建立,詞典缺檔時不影響鍵盤載入)=====
local ime, ime_failed
local bar = { kb = nil, keys = nil, sig = nil } -- 目前綁定的 VirtualKeyboard、其候選列按鍵、上次畫出的狀態簽章

local function get_artifact_path()
    if settings.artifact and settings.artifact ~= "" then return settings.artifact end
    local DataStorage = require("datastorage")
    return DataStorage:getDataDir() .. "/zhuyin/zhuyin-lite.zyb"
end

local update_bar -- 先宣告,get_ime 要用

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
            return fn -- UIManager 以函式本身辨識排程,取消時要用同一個函式
        end,
        cancel = function(fn) require("ui/uimanager"):unschedule(fn) end,
        clock = function() return require("ui/time").to_ms(require("ui/time").now()) end,
    }
    return ime
end

-- 輸入框轉接。replace(n, s) 在「一次」版面重算內完成「刪 n 個字再插入 s」,
-- 取代逐字 delChar/addChars(每次都會重排文字並要求重繪)。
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

-- ===== 候選列(觸控)=====

-- 換掉一個按鍵的文字(字太長時縮小字級,與 VirtualKey 的做法相同)
-- align_left:文字從鍵的最左邊開始排(不置中),內容增加時只往右長,左邊不動,電子紙上不會因為置中位置改變而留下殘影
local function set_label(vk, text, bold, scale, align_left)
    local cc = vk[1] and vk[1][1]
    if not cc then return false end
    if vk.label == text then return false end -- 文字沒變:不動、也不需要重繪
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

-- 只重繪「文字有變的按鍵」(取它們的外接矩形),不是整排。電子紙每次更新都很貴,範圍越小越快。
local function refresh_keys(changed)
    local kb = bar.kb
    if not kb or #changed == 0 then return end
    local x1, y1, x2, y2
    for _, vk in ipairs(changed) do
        local d = vk[1] and vk[1].dimen
        if not d then return end -- 尚未繪製過:隨鍵盤整體繪製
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

-- 注音條文字太長時截斷:打字時保留尾端(最新輸入),選字時保留開頭(目前的詞)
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

-- 依輸入法狀態更新候選列。內容與上次相同就完全不動(省電子紙重繪)。force = 重建按鍵後強制重畫。
--   注音條(第 2 格):打字時 = 已輸入的整串注音;選字時 = 還沒確認的注音。永遠只佔這一格,候選格不被占用。
--   打字階段:5 個候選格保持空白,最右一格是「轉換」
--   選字階段:5 個候選格是目前這個詞的候選,點一下就確認;‹ › 翻頁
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

-- KOReader 預設每按一個鍵都「反白 → 還原」,各強制重繪一次電子紙,然後才執行按鍵動作。
-- 候選列的按鍵一按整排就換字,反白毫無意義,一律關掉;注音鍵由設定決定(預設關,輸入框的回顯就是回饋)。
local function apply_key_highlight(kb)
    for r, row in ipairs(kb.layout or {}) do
        for _, vk in ipairs(row) do
            if r == keyboard.bar_row then
                vk.flash_keyboard = false
            elseif not settings.key_highlight then
                vk.flash_keyboard = false
            end -- 開啟時維持 KOReader 的全域設定(flash_keyboard)
        end
    end
end

-- VirtualKeyboard:addKeys 每次重建按鍵(換層、換配置)後呼叫:把候選列接上輸入法
local function bind(kb)
    apply_key_highlight(kb)
    bar.kb = kb
    bar.keys = kb.layout and kb.layout[keyboard.bar_row]
    local m = get_ime()
    if m then m.on_change = update_bar end
    update_bar(m, true)
end
keyboard.bind = bind -- 供測試使用

-- 掛在 VirtualKeyboard.addKeys 之後。重複載入本檔時只掛一次,但永遠綁到最新的版面。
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

-- ===== 輸入框轉接 =====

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

-- ← / →:選字階段 → 接受目前的詞、← 退回上一個詞;其他情況先確認已輸入的內容,再照常移動游標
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
                    -- 立即生效:開啟時把注音鍵恢復成全域設定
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
                    -- 記憶體:整個 KOReader 共用同一個 Lua 堆積,所以要量「測試前基準」與「測試後」的差
                    collectgarbage(); collectgarbage()
                    local base_kb = collectgarbage("count")
                    local t0 = clock()
                    local art = assert(zyb.open(get_artifact_path()))
                    local open_ms = clock() - t0
                    local r = bench.run(art, PLUGIN_DIR .. "/bench_cases.tsv", clock)
                    local peak_kb = collectgarbage("count")
                    art:close()
                    art = nil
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
