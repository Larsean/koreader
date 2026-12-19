--[[
zhuyin_ime.lua - Zhuyin input state machine. It does not depend on KOReader and can be tested
on a desktop with a fake text box.

The flow mimics a desktop IME ("type a whole string first, then confirm word by word from left to
right") and keeps e-ink redraws to a minimum:

  typing
    Type initial / medial / final symbols; a tone key or Space (first tone) ends a syllable. Nothing
    is decoded. The typed Zhuyin is shown as one string in the leftmost cell of the candidate row
    (syllables separated by spaces, a half-typed syllable appended at the end; the candidate cells
    stay blank and the rightmost one is the Convert button). The text box is left alone; with
    inline_echo the raw Zhuyin is also appended to it.
  convert
    Space (with no pending symbols) or the Convert button decodes the whole string at once and
    enters the selecting phase. Enter converts and commits the best sentence directly.
    "Auto-convert after a pause" is also available: once the last syllable is complete and no new
    input arrives within auto_delay seconds, the string is converted (never while symbols are
    still pending).
  selecting
    The text box shows "confirmed words + [current word] + rest of the best path"; the candidate row
    shows the candidates for the current word. Tapping a candidate confirms it and moves to the
    next word (the rest is decoded again with it as context); Space or Right accepts the current
    word and advances; Left or Backspace goes back one word (Backspace on the first word returns to
    typing); Enter accepts the best path for the rest and commits.
    The sentence is committed after the last word is confirmed. Typing further symbols extends the
    sentence instead of committing; punctuation or tapping elsewhere commits the current result.

Redraws: every edit of the text box is merged into one host.replace(n, text); the UI does not redraw
the candidate row while its content is unchanged (bar_state provides a signature to compare).

host interface (provided by the KOReader adapter):
  host.replace(n, s)        delete n characters before the cursor, then insert s (one redraw)
  host.add(s) / host.del()  fallback: character-by-character operations when replace is missing
UI interface: ime.on_change(ime) is called after every state change; ime:bar_state() feeds the
candidate row.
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

-- UTF-8 character array
local function chars_of(s)
    local t = {}
    for c in s:gmatch("[%z\1-\127\194-\244][\128-\191]*") do t[#t + 1] = c end
    return t
end
M.chars_of = chars_of

local MARK_L, MARK_R = "【", "】" -- marks the current word while selecting

local IME = {}
IME.__index = IME

-- opts.art: zyb artifact (required); opts.show_time: function or boolean (append {NNms} after the text while selecting)
-- opts.inline_echo: also write the raw Zhuyin into the text box while typing (number or function; off by default to save a text box relayout)
-- opts.max_syllables: buffer limit, converts automatically when reached (default 24); opts.page_size: candidates per page (default 5)
-- opts.auto_delay: seconds of pause before converting automatically (number or function; nil or 0 = off)
-- opts.schedule(fn, secs) -> handle / opts.cancel(handle): timer (the KOReader side uses UIManager:scheduleIn / unschedule)
-- opts.clock (wall-clock milliseconds) / opts.logger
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

-- Clears the composing state (keeps the context word ctx). Does not touch the text box.
function IME:reset()
    self:cancel_timer()
    self.syllables = {} -- buffer: completed syllables, e.g. "ㄨㄛˇ"
    self.pending = {} -- syllable not finished yet: symbols in the order typed
    self.selecting = false
    self.fixed = {} -- words confirmed while selecting { text, k, wid }
    self.consumed = 0 -- number of syllables consumed by the confirmed words
    self.segs = {} -- best-path segments of the remaining syllables { i, j, text, wid } (relative to the remaining syllables)
    self.items, self.page = {}, 0
    self.stage = {} -- characters currently written into the text box by the IME
    self.last_ms = 0
    self:notify()
end

-- Clears all state (including the context), without touching the text box (for external operations such as deleting the whole line)
function IME:clear()
    self.ctx = nil
    self:reset()
end

function IME:composing()
    return #self.syllables > 0 or #self.pending > 0
end

-- Arranges pending in the standard order: initial / medial / final
function IME:pending_string(with_tone)
    local slot = {}
    for _, ch in ipairs(self.pending) do slot[category(ch)] = ch end
    return (slot[1] or "") .. (slot[2] or "") .. (slot[3] or "") .. (with_tone or "")
end

-- Only these initials are real syllables on their own (zhi, chi, shi, ri, zi, ci, si).
-- The bare ㄅ, ㄆ ... in the dictionary are the symbols themselves and must not be taken
-- as first tone automatically.
local STANDALONE_INITIAL = { ["ㄓ"] = true, ["ㄔ"] = true, ["ㄕ"] = true, ["ㄖ"] = true,
    ["ㄗ"] = true, ["ㄘ"] = true, ["ㄙ"] = true }

-- Whether the pending symbols without a tone are certainly a complete syllable (can be taken as first tone without waiting for a tone key)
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

-- ===== text box content =====

function IME:fixed_text()
    local t = {}
    for _, f in ipairs(self.fixed) do t[#t + 1] = f.text end
    return table.concat(t)
end

-- Raw Zhuyin (the content of the typing phase)
function IME:raw_text()
    return table.concat(self.syllables) .. self:pending_string()
end

-- The complete composing text the text box should show now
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

-- Replaces the text box content with text: only the tail that differs is changed, merged into one host.replace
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

-- ===== auto-convert after a pause =====

function IME:cancel_timer()
    if self.timer and self.cancel then self.cancel(self.timer) end
    self.timer, self.timer_host = nil, nil
end

-- Restarts the timer after every input change. It runs only while typing, with syllables in the buffer (or a complete toneless syllable pending).
function IME:arm_timer(host)
    self:cancel_timer()
    local d = truthy(self.auto_delay)
    if not d or d <= 0 or not self.schedule then return end
    if self.selecting then return end
    if #self.pending > 0 then
        if not self:pending_valid() then return end -- half typed and not a syllable yet: do not convert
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
    self:arm_timer(host) -- the timer is cancelled here while selecting
    self:notify()
end

-- ===== convert and select =====

-- Decodes the remaining syllables and updates segs and the candidates.
function IME:analyze_rest()
    local rest = self:rest_syllables()
    local t0 = self.clock()
    local ok, res = pcall(self.art.convert, self.art, rest, { prev = self:prev_ctx() })
    self.last_ms = self.clock() - t0
    if ok and #res.segments > 0 then
        self.segs, self.items = res.segments, res.items
    else
        if not ok and self.logger then self.logger.warn("zhuyin: convert failed:", res) end
        -- nothing decodable: take the remaining syllables as one word as they are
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

-- Enters the selecting phase. Pending symbols that form a valid syllable (first tone) are added first; otherwise conversion is refused.
-- no_render: when the caller calls finish right away, the selecting screen need not be drawn first (saves one redraw).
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

-- Accepts everything and commits it (confirmed words + the best path for the rest), keeping the last word as context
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
    if pend then self.pending = pend end -- half-typed Zhuyin from the selecting phase: kept for the next input
    self:notify()
end

-- Confirms a word (item = { text, k, wid }) and advances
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

-- Accepts the current word (the first word of the best path) and advances
function IME:advance(host)
    local seg = self.segs[1]
    if not self.selecting or not seg then return false end
    return self:take(host, { text = seg.text, k = seg.j, wid = seg.wid })
end

-- Taps candidate number index on the candidate row
function IME:choose(host, index)
    local item = self.selecting and self.items[index]
    if not item then return false end
    return self:take(host, item)
end

-- Goes back one word; on the first word returns to the typing phase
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

-- ===== ordinary keys =====

-- Adds pending as one syllable to the buffer. While selecting, the remaining syllables are decoded again together with it (nothing is committed).
function IME:add_syllable(syl)
    if not self.art.syl[syl] then return false end
    self.syllables[#self.syllables + 1] = syl
    self.pending = {}
    if self.selecting then self:analyze_rest() end
    return true
end

-- quiet = do not redraw (the caller still changes pending and merges everything into one redraw)
function IME:push_syllable(host, tone, quiet)
    local syl = self:pending_string(tone)
    if not self.art.syl[syl] then return true end -- not a valid syllable: ignore this key press and leave it for the user to correct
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

-- End of the typing phase without converting: leave the raw Zhuyin in the text box
function IME:commit_raw(host)
    self.ctx = nil
    if self:composing() then
        self:write(host, self:raw_text()) -- the raw Zhuyin is put into the text box only on confirmation
        self:reset()
    else
        self:notify()
    end
end

-- The outside asks to confirm the current content (tap elsewhere, newline, closing the keyboard, ...)
function IME:commit(host)
    if self.selecting then
        self:finish(host)
    else
        self:commit_raw(host)
    end
end
IME.separate = IME.commit

-- Handles one input character. Returns true if handled; false if the caller should pass it to the text box unchanged.
function IME:key(host, ch)
    local cat = category(ch)
    if self.selecting then
        -- typing while selecting: append to the end of the sentence and decode the rest again, without committing the converted result
        if cat == 4 then
            if #self.pending == 0 then return true end
            return self:push_syllable(host, ch)
        end
        if ch == " " then
            if #self.pending > 0 then return self:push_syllable(host, "") end -- first tone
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
            -- a toneless complete syllable counts as first tone; this symbol starts the next syllable
            if self.selecting and #self.syllables >= self.max_syllables then return true end
            local full = not self.selecting and #self.syllables + 1 >= self.max_syllables
            self:push_syllable(host, "", true)
            if full then self:convert(host, true) end
            self.pending = { ch }
            self:render(host)
            return true
        end
        -- a symbol of the same category replaces the old one (same as libchewing)
        for i = #self.pending, 1, -1 do
            if category(self.pending[i]) == cat then table.remove(self.pending, i) end
        end
        self.pending[#self.pending + 1] = ch
        self:render(host)
        return true
    elseif cat == 4 then
        if #self.pending == 0 then return true end -- a tone key without symbols: ignore
        return self:push_syllable(host, ch)
    elseif ch == " " then
        if #self.pending > 0 then return self:push_syllable(host, "") end -- first tone
        if #self.syllables > 0 then self:convert(host); return true end
        self.ctx = nil
        return false
    elseif ch == "\n" then
        if (#self.pending == 0 and #self.syllables > 0) or self:pending_valid() then
            self:convert(host, true)
            self:finish(host) -- commit the best sentence right after converting (one redraw only)
            return true
        end
        if self:composing() then self:commit_raw(host); return true end
        self.ctx = nil
        return false
    else
        -- other characters (punctuation, digits, letters): confirm what was typed as it is, then type the character as it is
        self:commit_raw(host)
        return false
    end
end

-- Backspace. Returns true if handled; false if the caller should delete one character of the text box.
function IME:backspace(host)
    if self.selecting then
        if #self.pending > 0 then -- half-typed Zhuyin while selecting: remove that first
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

-- Arrow keys. Selecting: Right accepts the current word and advances, Left goes back one word.
-- Otherwise the typed content is confirmed first and false is returned so the caller moves the cursor as usual.
function IME:arrow(host, dir)
    if self.selecting then
        if dir > 0 then self:advance(host) else self:back_one(host) end
        return true
    end
    self:commit_raw(host)
    return false
end

-- Left on the first word does not leave the selecting phase (avoids accidental taps); otherwise same as back()
function IME:back_one(host)
    if #self.fixed == 0 then return false end
    return self:back(host)
end

-- ===== candidate row (touch) =====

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

-- Text of the Zhuyin strip: syllables separated by spaces; a half-typed syllable is appended directly (no marker: when a tone key or Space completes a syllable,
-- the text does not change, so this cell need not be redrawn)
function IME:strip_text(from)
    local parts = {}
    for i = from or 1, #self.syllables do parts[#parts + 1] = self.syllables[i] end
    if #self.pending > 0 then parts[#parts + 1] = self:pending_string() end
    return table.concat(parts, " ")
end

-- State of the candidate row for the UI. If the content is the same nothing needs to be redrawn: the UI compares signature.
--   idle      : everything blank
--   typing    : strip = the typed Zhuyin (whole string), chips empty (candidate cells stay blank), can_convert = conversion possible
--   selecting : strip = Zhuyin not confirmed yet (to compare with the current word), chips = candidates of the current word (index for choose)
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
