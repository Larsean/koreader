-- 鍵盤配置 + 候選列 + KOReader 轉接層測試(用假的 KOReader 模組;不是在真的 KOReader 裡跑)。
-- 用法: luajit plugins/zhuyin.koplugin/test/test_layout.lua dist/zhuyin-lite.zyb data/dachen.tsv <koreader 目錄>
local here = arg[0]:match("^(.*)/[^/]*$") or "."
package.path = here .. "/?.lua;" .. here .. "/../?.lua;" .. package.path -- 測試在 test/,被測模組在上一層
local art_path, dachen_path, kodir = arg[1], arg[2], arg[3]

local fails, checks = 0, 0
local function check(cond, msg)
    checks = checks + 1
    if not cond then fails = fails + 1; print("FAIL: " .. msg) end
end

-- ===== 假的 KOReader 環境 =====
local real_dofile = dofile
function dofile(p)
    if p:match("^frontend/") then p = kodir .. "/" .. p end
    return real_dofile(p)
end
local saved = {}
G_reader_settings = {
    readSetting = function(_, k, default)
        if saved[k] == nil then saved[k] = default end
        return saved[k]
    end,
    saveSetting = function(_, k, v) saved[k] = v end,
    nilOrTrue = function(_, k) return saved[k] == nil or saved[k] == true end,
}
local dirty = {}
package.preload["logger"] = function() return { dbg = function() end, info = function() end, warn = print } end
package.preload["gettext"] = function() return function(s) return s end end
package.preload["datastorage"] = function() return { getDataDir = function() return "/nonexistent" end } end
package.preload["ui/size"] = function() return { padding = { small = 2, default = 5 } } end
package.preload["ui/font"] = function() return { getFace = function(_, name, size) return { orig_size = size } end } end
package.preload["ui/time"] = function() return { now = function() return os.clock() * 1000 end, to_ms = function(x) return x end } end
package.preload["ui/geometry"] = function() return { new = function(_, t) return t end } end
local scheduled = {}
package.preload["ui/uimanager"] = function()
    return {
        setDirty = function(_, w, kind, region) dirty[#dirty + 1] = region end,
        scheduleIn = function(_, secs, fn) scheduled[#scheduled + 1] = { fn = fn, secs = secs } end,
        unschedule = function(_, fn) for i = #scheduled, 1, -1 do if scheduled[i].fn == fn then table.remove(scheduled, i) end end end,
    }
end
package.preload["ui/widget/container/leftcontainer"] = function() return { new = function(_, t) t.is_left = true; return t end } end
package.preload["ui/widget/horizontalgroup"] = function() return { new = function(_, t) return t end } end
package.preload["ui/widget/horizontalspan"] = function() return { new = function(_, t) return t end } end
package.preload["ui/widget/textwidget"] = function()
    return { new = function(_, t)
        local w = { text = t.text, face = t.face, bold = t.bold }
        function w:getWidth() return #self.text * 10 * (self.face.orig_size / 22) end -- 約每個位元組 10px
        function w:free() self.freed = true end
        return w
    end }
end
package.preload["util"] = function()
    -- 與 KOReader util.wrapMethod 相同語意(frontend/util.lua)
    local mt = { __call = function(self, ...)
        if self.before_callback then self.before_callback(self.target_table, ...) end
        if self.func then return self.func(...) end
    end }
    return { splitToChars = function(text)
        local t = {}
        for c in text:gmatch("[%z\1-\127\194-\244][\128-\191]*") do t[#t + 1] = c end
        return t
    end, wrapMethod = function(t, name, new_func, before)
        local old = t[name]
        local w = setmetatable({ target_table = t, target_field_name = name, old_func = old,
            before_callback = before, func = new_func or old,
            revert = function(self) if not self.reverted then self.target_table[self.target_field_name] = self.old_func; self.reverted = true end end,
            raw_call = function(self, ...) if self.old_func then return self.old_func(...) end end,
            raw_method_call = function(self, ...) return self:raw_call(self.target_table, ...) end,
        }, mt)
        t[name] = w
        return w
    end }
end
-- 假 VirtualKeyboard:addKeys 依真實的規則(寬度權重、label 取法)建立假按鍵
package.preload["ui/widget/virtualkeyboard"] = function()
    local VK = {}
    VK.__index = VK
    function VK:addKeys()
        local KEYS = self.KEYS
        local unit = #KEYS[1]
        local W = 1400
        self.layout = {}
        for i = 1, #KEYS do
            self.layout[i] = {}
            for j = 1, #KEYS[i] do
                local kc = KEYS[i][j][self.keyboard_layer or 2]
                local key, label
                if type(kc) == "table" then key, label = kc[1], kc.label else key = kc end
                label = label or KEYS[i][j].label or key
                local factor = (type(kc) == "table" and kc.width) or KEYS[i][j].width or 1.0
                local width = math.floor(W / unit * factor)
                local cc = { label_widget_placeholder = true, dimen = { w = width, h = 45 } }
                cc[1] = { text = label, free = function() end, getWidth = function() return 0 end }
                local vk = { flash_keyboard = true, key = key, label = label, width = width, bordersize = 0, [1] = { [1] = cc, dimen = { x = j * 100, y = i * 50, w = 90, h = 45 } } }
                vk.callback = function() self.inputbox:addChars(key) end -- 與真實預設行為相同:送出 key
                self.layout[i][j] = vk
            end
        end
    end
    return VK
end

local VK = require("ui/widget/virtualkeyboard")
local kb_module = require("zh_zhuyin_keyboard")
local ZI = require("zhuyin_ime")

-- ===== 1) 鍵位與 keymap.py 的標準大千一致 =====
local expect = {} -- qwerty 鍵 -> 注音符號
for line in io.lines(dachen_path) do
    local sym, key = line:match("^(%S+)\t(%S+)$")
    expect[key] = sym
end
local rows = { "1234567890-", "qwertyuiop", "asdfghjkl;", "zxcvbnm,./" }
local seen = 0
for r = 1, 4 do
    local row = kb_module.keys[1 + r] -- 第 1 列是候選列
    check(#row == #rows[r], "row " .. r .. " key count")
    for c = 1, #rows[r] do
        local key = rows[r]:sub(c, c)
        local kc = row[c][2]
        local got = type(kc) == "table" and kc[1] or kc
        check(got == expect[key], string.format("pos %s: layout=%s keymap=%s", key, tostring(got), tostring(expect[key])))
        check(type(kc) == "table" and kc.north ~= nil and kc.north == kc.alt_label, "swipe-up symbol on " .. key)
        check(row[c][4] ~= nil and row[c][4] ~= got, "symbol layer present for " .. key)
        seen = seen + 1
    end
end
local n_expect = 0
for _ in pairs(expect) do n_expect = n_expect + 1 end
check(seen == n_expect, string.format("all %d keymap symbols placed (layout has %d)", n_expect, seen))

-- ===== 2) 每列寬度合計 = 第一列鍵數(KOReader 以此為單位),整個鍵盤才會對齊 =====
local unit = #kb_module.keys[1]
check(unit == 8, "bar row has ‹ + strip + 5 + ›")
check(#kb_module.keys == 6, "six rows")
for r = 1, #kb_module.keys do
    local w = 0
    for _, k in ipairs(kb_module.keys[r]) do
        local kc = k[2]
        w = w + ((type(kc) == "table" and kc.width) or k.width or 1.0)
    end
    check(math.abs(w - unit) < 1e-9, string.format("row %d width = %.3f (want %d)", r, w, unit))
end
check(kb_module.min_layer == 2 and kb_module.max_layer == 4, "layer range")

-- ===== 3) 轉接層 + 候選列:假輸入框(含 charlist/charpos/initTextBox,走真實的直接編輯路徑)、假鍵盤 =====
local zyb = require("zyb")
local art = assert(zyb.open(art_path))
local st = G_reader_settings:readSetting("keyboard_chinese_zhuyin_settings")
st.artifact = art_path

local function new_inputbox()
    local ib = { charlist = {}, charpos = 1, layouts = 0, cursor_moves = 0 }
    function ib:initTextBox() self.layouts = self.layouts + 1 end -- 真實版會重排文字並要求重繪
    function ib:addChars(s)
        local added = ZI.chars_of(s)
        for i = #added, 1, -1 do table.insert(self.charlist, self.charpos, added[i]) end
        self.charpos = self.charpos + #added
        self:initTextBox(nil, true)
    end
    function ib:delChar()
        if self.charpos == 1 then return end
        self.charpos = self.charpos - 1
        table.remove(self.charlist, self.charpos)
        self:initTextBox()
    end
    function ib:leftChar() self.cursor_moves = self.cursor_moves + 1 end
    function ib:rightChar() self.cursor_moves = self.cursor_moves + 1 end
    function ib:delToStartOfLine() self.charlist, self.charpos = {}, 1 end
    function ib:clear() self.charlist, self.charpos = {}, 1 end
    for _, n in ipairs({ "upLine", "downLine", "unfocus", "onCloseKeyboard", "onTapTextBox", "onHoldTextBox", "onSwipeTextBox" }) do
        ib[n] = function() end
    end
    function ib:text() return table.concat(self.charlist) end
    return ib
end

local ib = new_inputbox()
local kb = setmetatable({ KEYS = kb_module.keys, inputbox = ib, keyboard_layer = 2 }, VK)
kb:addKeys()                          -- 真實流程:VirtualKeyboard:init → initLayer → addKeys(被我們掛的 hook 綁定候選列)
local unwrap = kb_module.wrapInputBox(ib) -- init 結尾
check(type(unwrap) == "function", "wrapInputBox returns unwrap fn")
check(kb_module.wrapInputBox(ib) == nil, "second wrap is a no-op")

local function bar_text(i) return kb.layout[1][2 + i][1][1][1].text end -- 候選格 i(第 1 列:‹ 注音條 c1..c5 ›)
-- 注音條的文字元件:鍵 → Frame → Center → LeftContainer → HorizontalGroup{ 間隔, 文字 }
local function strip_widget_of(layout) local c = layout[1][2][1][1][1]; if c.is_left then return c[1][2], c end; return c, c end -- 空白的初始狀態還是預設的置中元件
local function strip_text() return (strip_widget_of(kb.layout)).text end
local function bar_all()
    local t = {}
    for i = 1, 5 do t[i] = bar_text(i) end
    return t
end
local function tap_chip(i) kb.layout[1][2 + i].callback() end
local function tap_next() kb.layout[1][8].callback() end
local function tap_prev() kb.layout[1][1].callback() end

local function press_syllable(s)
    local cs = ZI.chars_of(s)
    for _, c in ipairs(cs) do ib:addChars(c) end
    if ZI.category(cs[#cs]) ~= 4 then ib:addChars(" ") end
end
local function strip_of(syls, extra)
    local chars = ZI.chars_of(table.concat(syls, " ") .. (extra or ""))
    if #chars <= 22 then return table.concat(chars) end
    return "…" .. table.concat(chars, "", #chars - 20)
end
local S4 = { "ㄨㄛˇ", "ㄉㄜ˙", "ㄕㄨ", "ㄓㄨㄛ" }
local S6 = { "ㄨㄛˇ", "ㄉㄜ˙", "ㄕㄨ", "ㄓㄨㄛ", "ㄧˇ", "ㄗˋ" }

-- 3a0) 按鍵反白:候選列一律關;注音鍵預設關(每次反白 = 額外兩次電子紙重繪)
for r, row in ipairs(kb.layout) do
    for _, vk in ipairs(row) do
        check(vk.flash_keyboard == false, string.format("key highlight off by default (row %d)", r))
    end
end

-- 3a) 閒置:候選列空白
check(bar_text(1) == " " and bar_text(5) == " " and strip_text() == " ", "bar blank when idle: [" .. strip_text() .. "]")

-- 3b) 打字階段:輸入框完全不動;已輸入的注音顯示在候選列(最新在右),每按一個鍵只重畫變動的那一格
local max_key_region_w = 0
local layouts_before = ib.layouts
for idx, x in ipairs(S6) do
    local d_before = #dirty
    press_syllable(x)
    if idx == 2 then -- 第 2 個音節:每個鍵只動「那一格」
        for k = d_before + 1, #dirty do max_key_region_w = math.max(max_key_region_w, dirty[k].w) end
    end
end
check(ib.layouts == layouts_before and ib:text() == "", "typing leaves the input box untouched (no layout, no text): '" .. ib:text() .. "'")
check(max_key_region_w > 0 and max_key_region_w <= 90, "each key press refreshes a single chip, region width " .. max_key_region_w)
check(strip_text() == strip_of(S6), "strip shows the typed zhuyin in one cell (newest kept): " .. strip_text())
check(bar_text(1) == " " and bar_text(4) == " ", "candidate cells stay empty while typing")
check(bar_text(5) == "Convert", "Convert button at the right end")
do -- 注音條靠左排,不置中:每次內容變動,文字的起點都固定
    local _, container = strip_widget_of(kb.layout)
    check(container.is_left and container.dimen.w > 0, "strip text is left-aligned (LeftContainer spanning the whole key)")
    local w1 = container.dimen.w
    ib:addChars("ㄋ")
    local _, c2 = strip_widget_of(kb.layout)
    check(c2.dimen.w == w1 and c2.is_left, "container (and so the text origin) does not move as the text grows")
    ib:delChar()
    -- 候選格仍是置中
    check(not kb.layout[1][7][1][1][1].is_left, "candidate cells stay centered")
end
do -- 注音條字級較小(約 0.7 倍),候選格字級維持不變
    local strip_face = (strip_widget_of(kb.layout)).face.orig_size
    local conv_face = kb.layout[1][7][1][1][1].face.orig_size
    check(strip_face < conv_face and strip_face <= math.floor(22 * 0.7), string.format("strip font smaller (%d) than candidate font (%d)", strip_face, conv_face))
    check(conv_face == 22, "candidate font size unchanged: " .. conv_face)
end
ib:addChars("ㄋ")
check(strip_text() == strip_of(S6, " ㄋ"), "half-typed symbol appended to the strip: " .. strip_text())
ib:addChars("ㄧ")
check(strip_text() == strip_of(S6, " ㄋㄧ"), "symbols accumulate: " .. strip_text())
ib:delChar(); ib:delChar()
check(strip_text() == strip_of(S6) and ib:text() == "", "backspace removes the half-typed symbols; box still untouched")

-- 3b2) 停頓自動轉換:UIManager 排了一個 0.6 秒的計時器(每個音節重新排,永遠只有一個)
check(#scheduled == 1 and math.abs(scheduled[1].secs - 0.6) < 1e-9, string.format("auto-convert scheduled once at 0.6s (%d timers)", #scheduled))

-- 3c) 計時器到點(或手動點「轉換」):一次重排;出現【】;候選列換成目前這個詞的候選
local conv = art:convert(S6)
local l0, d0 = ib.layouts, #dirty
do
    local timer = scheduled[1]
    scheduled[1] = nil
    timer.fn() -- UIManager 在 0.6 秒後會呼叫它
end
check(ib.layouts - l0 == 1, "convert = one input-box layout, got " .. (ib.layouts - l0))
check(ib:text() == "【" .. conv.segments[1].text .. "】" .. (function() local t = {} for i = 2, #conv.segments do t[#t + 1] = conv.segments[i].text end return table.concat(t) end)(), "converted text: " .. ib:text())
check(#dirty > d0, "bar refreshed once for the mode change")
for i = 1, math.min(5, #conv.items) do check(bar_text(i) == conv.items[i].text, "chip " .. i .. " = candidate of current word") end
do
    local r = dirty[#dirty]
    -- 「轉換」鍵 → 候選:只有第 1~5 格(與可能出現的 ›)變,‹ 沒變,所以區域不該從 ‹ 開始
    check(r and r.x <= kb.layout[1][3][1].dimen.x and r.x + r.w >= kb.layout[1][7][1].dimen.x and r.x >= kb.layout[1][2][1].dimen.x, "refresh region covers the 5 changed chips")
end

-- 3d) 點一個候選:確認並跳下一個詞;只重排一次;已確認的字不動
local pos = 1
for i = 2, math.min(5, #conv.items) do if conv.items[i].k == conv.items[1].k then pos = i; break end end
local item = conv.items[pos]
l0 = ib.layouts
tap_chip(pos)
check(ib.layouts - l0 == 1, "choose = one layout")
local rest = { table.unpack(S6, item.k + 1) }
local conv2 = art:convert(rest, { prev = item.wid })
check(ib:text():sub(1, #item.text) == item.text, "chosen word committed in place")
check(ib:text() == item.text .. "【" .. conv2.segments[1].text .. "】" .. (function() local t = {} for i = 2, #conv2.segments do t[#t + 1] = conv2.segments[i].text end return table.concat(t) end)(), "next word marked: " .. ib:text())
check(bar_text(1) == conv2.items[1].text, "candidates now for the next word")

-- 3e) 換層(重建按鍵)後,候選列由輸入法狀態重新填回
kb.keyboard_layer = 4; kb:addKeys()
check(bar_text(1) == conv2.items[1].text, "bar survives layer switch")
kb.keyboard_layer = 2; kb:addKeys()

-- 3f) → 接受目前的詞並前進(不移動游標);← 退回;一路確認到最後自動送出
ib.cursor_moves = 0
ib:rightChar()
check(ib.cursor_moves == 0, "→ in selecting advances, does not move the cursor")
ib:leftChar()
check(ib.cursor_moves == 0, "← in selecting steps back, does not move the cursor")
local guard = 0
while bar_text(1) ~= " " and guard < 20 do guard = guard + 1; ib:rightChar() end
check(not ib:text():find("【", 1, true), "all words confirmed, markers gone: " .. ib:text())
check(bar_text(1) == " ", "bar blank after the last word is confirmed")
ib.cursor_moves = 0
ib:rightChar()
check(ib.cursor_moves == 1, "idle → moves the cursor normally")

-- 3g) 翻頁:‹ › 只在可翻時顯示
ib:clear()
for _, x in ipairs(S4) do press_syllable(x) end
ib:addChars(" ")  -- 空白 = 轉換
local c4 = art:convert(S4)
check(kb.layout[1][1][1][1][1].text == " ", "no ‹ on first page")
if #c4.items > 5 then
    check(kb.layout[1][8][1][1][1].text == "›", "› shown when more candidates")
    tap_next()
    check(bar_text(1) == c4.items[6].text, "page 2 first chip")
    tap_prev()
    check(bar_text(1) == c4.items[1].text, "back to page 1")
end

-- 3h) 退格:逐詞退回,再回到打字階段;Enter 直接送出最佳句
ib:delChar()   -- 在第一個詞時退格 → 回到打字階段
check(ib:text() == "", "backspace at first word → converted text removed: '" .. ib:text() .. "'")
check(strip_text() == strip_of(S4) and bar_text(5) == "Convert", "bar back to typing, strip shows the typed zhuyin: " .. strip_text())
ib:addChars("\n")
check(ib:text() == art:decode(S4), "Enter commits the best sentence: " .. ib:text())

-- 3i) 標點、點選別處
ib:clear()
for _, x in ipairs({ "ㄋㄧˇ", "ㄏㄠˇ" }) do press_syllable(x) end
ib:addChars("，")
check(ib:text() == "ㄋㄧˇㄏㄠˇ，", "punctuation commits raw then inserts")
ib:clear()
for _, x in ipairs(S4) do press_syllable(x) end
ib:addChars(" ")
ib:onTapTextBox()
check(ib:text() == art:decode(S4) and bar_text(1) == " ", "tap elsewhere while selecting accepts the best path: " .. ib:text())

-- 3j) 卸載:候選列不再綁定,輸入法回到原樣輸入
unwrap()
check(kb_module.keys == kb.KEYS, "keys intact")
ib:clear(); ib:addChars("x")
check(ib:text() == "x", "after unwrap input is passthrough")

-- 3k) 切換到別的鍵盤配置:addKeys 的 hook 不能誤綁
local other = setmetatable({ KEYS = { { { "a", "a", "a", "a" } } }, inputbox = new_inputbox(), keyboard_layer = 2 }, VK)
other:addKeys()
check(#other.layout == 1, "other layouts unaffected by hook")

-- ===== 4) 選單 =====
local function find_item(items, key)
    for _, it in ipairs(items) do if it.text and it.text:find(key, 1, true) then return it end end
    for _, it in ipairs(items) do if it.text_func and it.text_func():find(key, 1, true) then return it end end
end
local items = kb_module:genMenuItems()
local t_time = find_item(items, "decode time")
check(t_time and t_time.checked_func() == false, "menu: show_time default off")
t_time.callback()
check(saved["keyboard_chinese_zhuyin_settings"].show_time == true, "menu toggles save settings")

-- 自動轉換時間:子選單是單選,預設 0.6 秒;改成「關閉」後不再排程
local t_auto = find_item(items, "Auto-convert after pause")
check(t_auto and t_auto.text_func():find("0.6", 1, true), "menu shows the current delay: " .. tostring(t_auto and t_auto.text_func()))
local radios = t_auto.sub_item_table
check(#radios == 5 and radios[3].checked_func() and not radios[1].checked_func(), "0.6 s selected by default")
radios[1].callback()
check(saved["keyboard_chinese_zhuyin_settings"].auto_delay == 0 and radios[1].checked_func(), "can switch auto-convert off")
do
    local ibx = new_inputbox()
    local kbx = setmetatable({ KEYS = kb_module.keys, inputbox = ibx, keyboard_layer = 2 }, VK)
    kbx:addKeys()
    local un = kb_module.wrapInputBox(ibx)
    scheduled = {}
    ibx:addChars("ㄋ"); ibx:addChars("ㄧ"); ibx:addChars("ˇ")
    check(#scheduled == 0, "no timer scheduled when auto-convert is off")
    un()
end
radios[4].callback() -- 0.7 秒
do
    local ibx = new_inputbox()
    local kbx = setmetatable({ KEYS = kb_module.keys, inputbox = ibx, keyboard_layer = 2 }, VK)
    kbx:addKeys()
    local un = kb_module.wrapInputBox(ibx)
    scheduled = {}
    ibx:addChars("ㄋ"); ibx:addChars("ㄧ"); ibx:addChars("ˇ")
    check(#scheduled == 1 and math.abs(scheduled[1].secs - 0.7) < 1e-9, "new delay takes effect immediately")
    un()
    check(#scheduled == 0, "closing the keyboard cancels the pending timer")
end

-- 輸入框回顯:預設關;打開後打字階段也把原始注音寫進輸入框
local t_echo = find_item(items, "Also show typed zhuyin")
check(t_echo and t_echo.checked_func() == false, "menu: inline echo default off")
t_echo.callback()
do
    local ibx = new_inputbox()
    local kbx = setmetatable({ KEYS = kb_module.keys, inputbox = ibx, keyboard_layer = 2 }, VK)
    kbx:addKeys()
    local un = kb_module.wrapInputBox(ibx)
    ibx:addChars("ㄋ"); ibx:addChars("ㄧ"); ibx:addChars("ˇ")
    check(ibx:text() == "ㄋㄧˇ", "inline echo on: typed zhuyin also appears in the box: '" .. ibx:text() .. "'")
    un()
end
t_echo.callback() -- 還原

-- 按鍵反白選項:預設關;打開後注音鍵恢復反白(全域設定),候選列仍然不反白
local t_hi = find_item(items, "Highlight typing keys")
check(t_hi and t_hi.checked_func() == false, "menu: key highlight default off")
local kb2 = setmetatable({ KEYS = kb_module.keys, inputbox = new_inputbox(), keyboard_layer = 2 }, VK)
kb2:addKeys()
t_hi.callback()
check(t_hi.checked_func() == true, "menu: key highlight on")
local bar_on, typing_on = 0, 0
for r, row in ipairs(kb2.layout) do
    for _, vk in ipairs(row) do
        if r == 1 then bar_on = bar_on + (vk.flash_keyboard and 1 or 0) else typing_on = typing_on + (vk.flash_keyboard and 1 or 0) end
    end
end
check(bar_on == 0, "candidate bar never highlights")
check(typing_on > 0, "typing keys highlight again when enabled")
-- 重建按鍵(換層)後仍遵守設定
kb2.keyboard_layer = 4; kb2:addKeys()
local still = 0
for r, row in ipairs(kb2.layout) do for _, vk in ipairs(row) do if r > 1 and vk.flash_keyboard then still = still + 1 end end end
check(still > 0, "setting persists across layer rebuild")

-- 注音條太長時:打字保留尾端(最新輸入),並以 … 標示
do
    local long = {}
    for i = 1, 10 do long[#long + 1] = "ㄨㄛˇ" end
    local ibx = new_inputbox()
    local kbx = setmetatable({ KEYS = kb_module.keys, inputbox = ibx, keyboard_layer = 2 }, VK)
    kbx:addKeys()
    local un = kb_module.wrapInputBox(ibx)
    for _, x in ipairs(long) do for _, c in ipairs(ZI.chars_of(x)) do ibx:addChars(c) end end
    local txt = (strip_widget_of(kbx.layout)).text
    check(#ZI.chars_of(txt) <= 22 and txt:sub(1, 3) == "…", "long strip truncated keeping the newest input: " .. txt)
    un()
end

print(string.format("checks=%d failures=%d", checks, fails))
os.exit(fails == 0 and 0 or 1)
