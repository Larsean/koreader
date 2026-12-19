--[[
zhuyin_ime.lua — 注音輸入狀態機(不依賴 KOReader,可在電腦上用假輸入框測試)。

流程仿電腦輸入法「先打完一整串,再由左至右逐詞確認」,並盡量減少電子紙重繪:

  打字階段(typing)
    敲聲母/介音/韻母,按聲調鍵或空白(一聲)結束一個音節。不解碼。已輸入的注音串成一整串顯示在候選列
    最左邊的「注音條」(音節以空白分隔,打到一半的直接接在最後;候選格保持空白,最右邊是「轉換」鍵),
    不必改動輸入框;需要時可用 inline_echo 同時把原始注音附加到輸入框。
  轉換(convert)
    空白(沒有待輸入符號時)或點「轉換」:整串一次解碼,進入選字階段。Enter 則是轉換後直接送出最佳句。
    也可以設定「停頓自動轉換」:最後一個音節完成後,超過 auto_delay 秒沒有新輸入就自動轉換
    (打到一半、還有待輸入符號時不會轉換)。
  選字階段(selecting)
    輸入框顯示「已確認的詞 + 【目前的詞】 + 其餘最佳路徑」;候選列顯示「目前這個詞」的候選。
    點候選 = 確認它並跳到下一個詞(之後的部分以它為前文重新解碼);空白或 → = 接受目前的詞並前進;
    ← 或退格 = 退回上一個詞(已在第一個詞時,退格會回到打字階段);Enter = 接受其餘最佳路徑並送出。
    最後一個詞確認後自動送出。接著打新的注音符號、輸入標點或點選別處,也會先送出目前的轉換結果。

重繪:輸入框的每次修改合併成一次 host.replace(n, text);候選列內容沒變時 UI 不重繪(bar_state 供 UI 比對)。

host 介面(由 KOReader 端的轉接層提供):
  host.replace(n, s)  刪除游標前 n 個字,再插入 s(要在一次重繪內完成)
  host.add(s) / host.del()  備援:沒有 replace 時以逐字操作代替
UI 介面:ime.on_change(ime) 在狀態改變後呼叫;ime:bar_state() 給候選列。
]]

local M = {}

local INITIALS, MEDIALS, FINALS, TONES = {}, {}, {}, {}
for c in ("ㄅㄆㄇㄈㄉㄊㄋㄌㄍㄎㄏㄐㄑㄒㄓㄔㄕㄖㄗㄘㄙ"):gmatch("[\227-\239][\128-\191]*") do INITIALS[c] = true end
for c in ("ㄧㄨㄩ"):gmatch("[\227-\239][\128-\191]*") do MEDIALS[c] = true end
for c in ("ㄚㄛㄜㄝㄞㄟㄠㄡㄢㄣㄤㄥㄦ"):gmatch("[\227-\239][\128-\191]*") do FINALS[c] = true end
for _, c in ipairs({ "ˊ", "ˇ", "ˋ", "˙" }) do TONES[c] = true end

local function category(ch)
    if INITIALS[ch] then return 1 end
    if MEDIALS[ch] then return 2 end
    if FINALS[ch] then return 3 end
    if TONES[ch] then return 4 end
end
M.category = category

-- UTF-8 字元陣列
local function chars_of(s)
    local t = {}
    for c in s:gmatch("[%z\1-\127\194-\244][\128-\191]*") do t[#t + 1] = c end
    return t
end
M.chars_of = chars_of

local MARK_L, MARK_R = "【", "】" -- 選字階段標示「目前的詞」

local IME = {}
IME.__index = IME

-- opts.art: zyb artifact(必要);opts.show_time: 函式或布林(選字階段在文字後面附 {NNms})
-- opts.inline_echo: 打字階段是否也把原始注音寫進輸入框(數字或函式;預設關,省一次輸入框重排)
-- opts.max_syllables: 緩衝區上限,到了就自動轉換(預設 24);opts.page_size: 候選列一頁幾個(預設 5)
-- opts.auto_delay: 停頓幾秒後自動轉換(數字或函式;nil 或 0 = 關閉)
-- opts.schedule(fn, secs) → handle / opts.cancel(handle): 計時器(KOReader 端用 UIManager:scheduleIn / unschedule)
-- opts.clock(毫秒的牆上時間)/ opts.logger
function M.new(opts)
    local self = setmetatable({}, IME)
    self.art = assert(opts.art, "art required")
    self.show_time = opts.show_time
    self.max_syllables = opts.max_syllables or 24
    self.page_size = opts.page_size or 5
    self.clock = opts.clock or function() return os.clock() * 1000 end
    self.logger = opts.logger
    self.auto_delay = opts.auto_delay
    self.inline_echo = opts.inline_echo
    self.schedule, self.cancel = opts.schedule, opts.cancel
    self.timer, self.timer_host = nil, nil
    self.on_change = nil
    self.ctx = nil
    self:reset()
    return self
end

local function truthy(v)
    if type(v) == "function" then return v() end
    return v
end

function IME:notify()
    if self.on_change then self.on_change(self) end
end

-- 清空組字狀態(保留前文 ctx)。不動輸入框。
function IME:reset()
    self:cancel_timer()
    self.syllables = {} -- 緩衝區:已完成的音節,例如 "ㄨㄛˇ"
    self.pending = {} -- 尚未結束的音節:依輸入順序的符號
    self.selecting = false
    self.fixed = {} -- 選字階段已確認的詞 { text, k, wid }
    self.consumed = 0 -- 已確認的詞吃掉的音節數
    self.segs = {} -- 其餘音節的最佳路徑詞段 { i, j, text, wid }(相對於其餘音節)
    self.items, self.page = {}, 0
    self.stage = {} -- 目前由輸入法寫在輸入框裡的字元
    self.last_ms = 0
    self:notify()
end

-- 清空全部狀態(含前文),不動輸入框(用於整行被刪除、清空等外部操作)
function IME:clear()
    self.ctx = nil
    self:reset()
end

function IME:composing()
    return #self.syllables > 0 or #self.pending > 0
end

-- 把 pending 依 聲母/介音/韻母 排成標準順序
function IME:pending_string(with_tone)
    local slot = {}
    for _, ch in ipairs(self.pending) do slot[category(ch)] = ch end
    return (slot[1] or "") .. (slot[2] or "") .. (slot[3] or "") .. (with_tone or "")
end

-- 單獨一個聲母只有這幾個是真的音節(知、吃、詩、日、資、雌、思);詞典裡的 ㄅ、ㄆ… 是符號本身,不能自動當作一聲
local STANDALONE_INITIAL = { ["ㄓ"] = true, ["ㄔ"] = true, ["ㄕ"] = true, ["ㄖ"] = true,
    ["ㄗ"] = true, ["ㄘ"] = true, ["ㄙ"] = true }

-- 沒打聲調的組合是否「確定是完整音節」(可以當作一聲,不必等聲調鍵)
function IME:pending_valid()
    if #self.pending == 0 or not self.art.syl[self:pending_string("")] then return false end
    if #self.pending == 1 and category(self.pending[1]) == 1 then
        return STANDALONE_INITIAL[self.pending[1]] == true
    end
    return true
end

function IME:rest_syllables()
    local r = {}
    for i = self.consumed + 1, #self.syllables do r[#r + 1] = self.syllables[i] end
    return r
end

function IME:prev_ctx()
    local f = self.fixed[#self.fixed]
    if f then return f.wid end
    return self.ctx
end

-- ===== 輸入框內容 =====

function IME:fixed_text()
    local t = {}
    for _, f in ipairs(self.fixed) do t[#t + 1] = f.text end
    return table.concat(t)
end

-- 原始注音(打字階段的內容)
function IME:raw_text()
    return table.concat(self.syllables) .. self:pending_string()
end

-- 目前輸入框應顯示的完整組字文字
function IME:display_text()
    if not self.selecting then
        return truthy(self.inline_echo) and self:raw_text() or ""
    end
    local t = { self:fixed_text() }
    for k, seg in ipairs(self.segs) do
        if k == 1 then
            t[#t + 1] = MARK_L .. seg.text .. MARK_R
        else
            t[#t + 1] = seg.text
        end
    end
    if truthy(self.show_time) then t[#t + 1] = string.format("{%.0fms}", self.last_ms) end
    return table.concat(t)
end

-- 把輸入框內容換成 text:只改與舊內容不同的尾端,而且合併成一次 host.replace
function IME:write(host, text)
    local new = chars_of(text)
    local old = self.stage
    local common = 0
    local m = math.min(#old, #new)
    while common < m and old[common + 1] == new[common + 1] do common = common + 1 end
    local ndel = #old - common
    local add = ""
    if #new > common then
        local t = {}
        for k = common + 1, #new do t[#t + 1] = new[k] end
        add = table.concat(t)
    end
    if ndel > 0 or add ~= "" then
        if host.replace then
            host.replace(ndel, add)
        else
            for _ = 1, ndel do host.del() end
            if add ~= "" then host.add(add) end
        end
    end
    self.stage = new
end

-- ===== 停頓自動轉換 =====

function IME:cancel_timer()
    if self.timer and self.cancel then self.cancel(self.timer) end
    self.timer, self.timer_host = nil, nil
end

-- 每次輸入內容改變後重新計時。只有「打字階段、緩衝區有音節、沒有待輸入符號」才計時。
function IME:arm_timer(host)
    self:cancel_timer()
    local d = truthy(self.auto_delay)
    if not d or d <= 0 or not self.schedule then return end
    if self.selecting then return end
    if #self.pending > 0 then
        if not self:pending_valid() then return end -- 打到一半、還不是音節:不轉換
    elseif #self.syllables == 0 then
        return
    end
    self.timer_host = host
    self.timer = self.schedule(function()
        self.timer = nil
        self:on_timer()
    end, d)
end

function IME:on_timer()
    local host = self.timer_host
    self.timer_host = nil
    if host and not self.selecting and (#self.syllables > 0 or self:pending_valid())
        and (#self.pending == 0 or self:pending_valid()) then
        self:convert(host)
    end
end

function IME:render(host)
    self:write(host, self:display_text())
    self:arm_timer(host) -- 選字階段會在這裡取消計時
    self:notify()
end

-- ===== 轉換與選字 =====

-- 對「其餘音節」做解碼,更新 segs 與候選。
function IME:analyze_rest()
    local rest = self:rest_syllables()
    local t0 = self.clock()
    local ok, res = pcall(self.art.convert, self.art, rest, { prev = self:prev_ctx() })
    self.last_ms = self.clock() - t0
    if ok and #res.segments > 0 then
        self.segs, self.items = res.segments, res.items
    else
        if not ok and self.logger then self.logger.warn("zhuyin: convert failed:", res) end
        -- 解不出來:把其餘音節原樣當成一個詞
        local raw = table.concat(rest)
        self.segs = { { i = 1, j = #rest, text = raw, wid = nil } }
        self.items = { { text = raw, k = #rest, wid = nil } }
    end
    self.page = 0
    if self.logger then
        self.logger.dbg(string.format("zhuyin: convert rest=%d segs=%d items=%d %.1fms",
            #rest, #self.segs, #self.items, self.last_ms))
    end
end

-- 進入選字階段。待輸入符號若剛好是合法音節(一聲)就先補上;否則拒絕轉換。
-- no_render:呼叫端接著要立刻 finish 時,不必先畫出選字畫面(省一次重繪)。
function IME:convert(host, no_render)
    if #self.pending > 0 then
        if not self:pending_valid() then return false end
        local syl = self:pending_string("")
        self.syllables[#self.syllables + 1] = syl
        self.pending = {}
    end
    if #self.syllables == 0 then return false end
    self.selecting = true
    self.fixed, self.consumed = {}, 0
    self:analyze_rest()
    if not no_render then self:render(host) end
    return true
end

-- 接受目前所有結果並送出(已確認的詞 + 其餘最佳路徑),保留最後一個詞當前文
function IME:finish(host, keep_pending)
    local pend = keep_pending and self.pending or nil
    local t = { self:fixed_text() }
    local last_wid = (self.fixed[#self.fixed] or {}).wid
    if self.consumed < #self.syllables then
        for _, seg in ipairs(self.segs) do t[#t + 1] = seg.text; last_wid = seg.wid end
    end
    self:write(host, table.concat(t))
    self:reset()
    self.ctx = last_wid
    if pend then self.pending = pend end -- 選字期間已經打了一半的注音:留給下一段輸入
    self:notify()
end

-- 確認一個詞(item = { text, k, wid })並前進
function IME:take(host, item)
    self.fixed[#self.fixed + 1] = { text = item.text, k = item.k, wid = item.wid }
    self.consumed = self.consumed + item.k
    if self.consumed >= #self.syllables then
        self:finish(host, true)
    else
        self:analyze_rest()
        self:render(host)
    end
    return true
end

-- 接受「目前的詞」(最佳路徑的第一個詞)並前進
function IME:advance(host)
    local seg = self.segs[1]
    if not self.selecting or not seg then return false end
    return self:take(host, { text = seg.text, k = seg.j, wid = seg.wid })
end

-- 點選候選列第 index 個候選
function IME:choose(host, index)
    local item = self.selecting and self.items[index]
    if not item then return false end
    return self:take(host, item)
end

-- 退回上一個詞;已在第一個詞時回到打字階段
function IME:back(host)
    if not self.selecting then return false end
    local f = table.remove(self.fixed)
    if f then
        self.consumed = self.consumed - f.k
        self:analyze_rest()
    else
        self.selecting = false
        self.segs, self.items, self.page = {}, {}, 0
    end
    self:render(host)
    return true
end

-- ===== 一般按鍵 =====

-- 把 pending 當作一個音節加入緩衝區。選字階段中就連同其餘音節重新解碼(不送出任何東西)。
function IME:add_syllable(syl)
    if not self.art.syl[syl] then return false end
    self.syllables[#self.syllables + 1] = syl
    self.pending = {}
    if self.selecting then self:analyze_rest() end
    return true
end

-- quiet = 不重繪(呼叫端接著還要改 pending,合併成一次重繪)
function IME:push_syllable(host, tone, quiet)
    local syl = self:pending_string(tone)
    if not self.art.syl[syl] then return true end -- 不是合法音節:忽略這次按鍵,留著讓使用者修正
    if self.selecting and #self.syllables >= self.max_syllables then return true end
    self:add_syllable(syl)
    if quiet then return true end
    if not self.selecting and #self.syllables >= self.max_syllables then
        self:convert(host)
    else
        self:render(host)
    end
    return true
end

-- 打字階段結束但不轉換:把原始注音留在輸入框
function IME:commit_raw(host)
    self.ctx = nil
    if self:composing() then
        self:write(host, self:raw_text()) -- 確認時才把原始注音放進輸入框
        self:reset()
    else
        self:notify()
    end
end

-- 外部要求「確認目前內容」(點選別處、換行、關閉鍵盤等)
function IME:commit(host)
    if self.selecting then
        self:finish(host)
    else
        self:commit_raw(host)
    end
end
IME.separate = IME.commit

-- 處理一個輸入字元。回傳 true 表示已處理;false 表示呼叫端應原樣交給輸入框。
function IME:key(host, ch)
    local cat = category(ch)
    if self.selecting then
        -- 選字階段繼續打字:接在句尾、重新解碼其餘部分,不會自動送出已轉換的結果
        if cat == 4 then
            if #self.pending == 0 then return true end
            return self:push_syllable(host, ch)
        end
        if ch == " " then
            if #self.pending > 0 then return self:push_syllable(host, "") end -- 一聲
            return self:advance(host)
        end
        if ch == "\n" then
            if self:pending_valid() then self:add_syllable(self:pending_string("")) end
            self:finish(host)
            return true
        end
        if not cat then
            self:finish(host)
            self.ctx = nil
            return false
        end
    end
    if cat and cat <= 3 then
        local maxcat = 0
        for _, p in ipairs(self.pending) do maxcat = math.max(maxcat, category(p)) end
        if cat <= maxcat and self:pending_valid() then
            -- 沒有輸入聲調的組合視為一聲,這個符號開始下一個音節
            if self.selecting and #self.syllables >= self.max_syllables then return true end
            local full = not self.selecting and #self.syllables + 1 >= self.max_syllables
            self:push_syllable(host, "", true)
            if full then self:convert(host, true) end
            self.pending = { ch }
            self:render(host)
            return true
        end
        -- 同類符號取代舊的(與 libchewing 相同)
        for i = #self.pending, 1, -1 do
            if category(self.pending[i]) == cat then table.remove(self.pending, i) end
        end
        self.pending[#self.pending + 1] = ch
        self:render(host)
        return true
    elseif cat == 4 then
        if #self.pending == 0 then return true end -- 沒有符號就按聲調:忽略
        return self:push_syllable(host, ch)
    elseif ch == " " then
        if #self.pending > 0 then return self:push_syllable(host, "") end -- 一聲
        if #self.syllables > 0 then self:convert(host); return true end
        self.ctx = nil
        return false
    elseif ch == "\n" then
        if (#self.pending == 0 and #self.syllables > 0) or self:pending_valid() then
            self:convert(host, true)
            self:finish(host) -- 轉換後直接送出最佳句(只重繪一次)
            return true
        end
        if self:composing() then self:commit_raw(host); return true end
        self.ctx = nil
        return false
    else
        -- 其他字元(標點、數字、英文):先把已輸入的原樣確認,再原樣輸入
        self:commit_raw(host)
        return false
    end
end

-- 退格。回傳 true 表示已處理;false 表示呼叫端應刪一個輸入框字元。
function IME:backspace(host)
    if self.selecting then
        if #self.pending > 0 then -- 選字期間打了一半的注音:先退這個
            table.remove(self.pending)
            self:render(host)
            return true
        end
        return self:back(host)
    end
    if #self.pending > 0 then
        table.remove(self.pending)
    elseif #self.syllables > 0 then
        table.remove(self.syllables)
    else
        self.ctx = nil
        return false
    end
    if not self:composing() then
        self:write(host, "")
        self:reset()
    else
        self:render(host)
    end
    return true
end

-- 方向鍵。選字階段:→ 接受目前的詞並前進,← 退回上一個詞。
-- 其他情況先把已輸入的內容確認,回傳 false 讓呼叫端照常移動游標。
function IME:arrow(host, dir)
    if self.selecting then
        if dir > 0 then self:advance(host) else self:back_one(host) end
        return true
    end
    self:commit_raw(host)
    return false
end

-- ← 在第一個詞時不要跳出選字階段(避免誤觸),其餘同 back()
function IME:back_one(host)
    if #self.fixed == 0 then return false end
    return self:back(host)
end

-- ===== 候選列(觸控)=====

function IME:page_items()
    local res = {}
    if not self.selecting then return res end
    local first = self.page * self.page_size
    for i = 1, self.page_size do
        local item = self.items[first + i]
        if item then res[#res + 1] = { index = first + i, item = item } end
    end
    return res
end

function IME:has_prev_page() return self.selecting and self.page > 0 end
function IME:has_next_page() return self.selecting and (self.page + 1) * self.page_size < #self.items end

function IME:page_next()
    if not self:has_next_page() then return false end
    self.page = self.page + 1
    self:notify()
    return true
end

function IME:page_prev()
    if not self:has_prev_page() then return false end
    self.page = self.page - 1
    self:notify()
    return true
end

-- 注音條文字:音節以空白分隔;打到一半的音節直接接在最後(不加標記:按聲調鍵或空格完成音節時,
-- 文字不變,這一格就不必重畫)
function IME:strip_text(from)
    local parts = {}
    for i = from or 1, #self.syllables do parts[#parts + 1] = self.syllables[i] end
    if #self.pending > 0 then parts[#parts + 1] = self:pending_string() end
    return table.concat(parts, " ")
end

-- 給 UI 的候選列狀態。內容相同就不需要重繪:UI 以 signature 比對。
--   idle      :全部空白
--   typing    :strip = 已輸入的注音(整串),chips 為空(候選格保持空白),can_convert = 可以轉換
--   selecting :strip = 還沒確認的注音(對照目前的詞),chips = 目前這個詞的候選(index 供 choose)
function IME:bar_state()
    local st = { mode = "idle", strip = "", chips = {}, has_prev = false, has_next = false, can_convert = false }
    if self.selecting then
        st.mode = "selecting"
        st.strip = self:strip_text(self.consumed + 1)
        st.chips = self:page_items()
        st.has_prev, st.has_next = self:has_prev_page(), self:has_next_page()
    elseif self:composing() then
        st.mode = "typing"
        st.strip = self:strip_text()
        st.can_convert = #self.syllables > 0 or self:pending_valid()
    end
    local parts = { st.mode, st.has_prev and "1" or "0", st.has_next and "1" or "0",
        st.can_convert and "1" or "0", st.strip }
    for _, c in ipairs(st.chips) do parts[#parts + 1] = c.index .. ":" .. c.item.text end
    st.signature = table.concat(parts, "|")
    return st
end

M.IME = IME
return M
