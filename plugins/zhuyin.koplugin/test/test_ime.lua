-- Zhuyin input state machine test (fake text box).
-- Usage: luajit plugins/zhuyin.koplugin/test/test_ime.lua dist/zhuyin-lite.zyb data/lua_cases_lite.tsv [sentences] [inline|noinline]
local here = arg[0]:match("^(.*)/[^/]*$") or "."
package.path = here .. "/?.lua;" .. here .. "/../?.lua;" .. package.path -- the tests are in test/, the modules under test one level up
local zyb = require("zyb")
local ZI = require("zhuyin_ime")

local art = assert(zyb.open(arg[1]))
local cases_path, limit = arg[2], tonumber(arg[3] or "300")
-- arg[4] == "noinline": the raw Zhuyin is not written into the text box while typing (default behavior, it is shown in the candidate row); otherwise it is echoed as well
local INLINE = arg[4] ~= "noinline"
local function E(s) return INLINE and s or "" end -- the raw Zhuyin the text box "should contain" while typing
local function newime(opts)
    opts = opts or {}
    opts.art = art
    opts.inline_echo = INLINE
    return ZI.new(opts)
end
print("mode: " .. (INLINE and "inline echo ON" or "inline echo OFF (zhuyin shown in the candidate bar)"))

local fails, checks = 0, 0
local function check(cond, msg)
    checks = checks + 1
    if not cond then
        fails = fails + 1
        if fails <= 20 then print("FAIL: " .. msg) end
    end
end

-- Fake text box (edited at the end only). renders = number of "redraws" of the text box (one per replace / direct input)
local function new_host(no_replace)
    local h = { buf = {}, renders = 0, dels = 0 }
    local function del_n(n) for _ = 1, n do table.remove(h.buf) end h.dels = h.dels + n end
    local function add_s(s) for _, c in ipairs(ZI.chars_of(s)) do h.buf[#h.buf + 1] = c end end
    if not no_replace then
        function h.replace(n, s) h.renders = h.renders + 1; del_n(n); add_s(s) end
    end
    function h.add(s) h.renders = h.renders + 1; add_s(s) end
    function h.del() h.renders = h.renders + 1; del_n(1) end
    function h.text() return table.concat(h.buf) end
    return h
end

-- same dispatch as the KOReader adapter: if the IME does not handle a key it is written into the text box directly
local function press(ime, host, ch)
    if not ime:key(host, ch) then host.add(ch) end
end
local function type_syllable(ime, host, syl)
    local cs = ZI.chars_of(syl)
    for _, c in ipairs(cs) do press(ime, host, c) end
    if ZI.category(cs[#cs]) ~= 4 then press(ime, host, " ") end -- first tone
end
local function split(s, sep)
    local t = {}
    for piece in (s .. sep):gmatch("(.-)" .. sep) do t[#t + 1] = piece end
    return t
end
local function typed(syls, opts)
    opts = opts or {}
    local ime = newime({ max_syllables = opts.max_syllables })
    local host = new_host(opts.no_replace)
    for _, x in ipairs(syls) do type_syllable(ime, host, x) end
    return ime, host
end
local function raw_of(syls) return table.concat(syls) end
local function segtext(segs, from)
    local t = {}
    for i = from or 1, #segs do t[#t + 1] = segs[i].text end
    return table.concat(t)
end
local function expect_selecting(fixed, segs)
    return fixed .. "【" .. segs[1].text .. "】" .. segtext(segs, 2)
end
local S4 = { "ㄨㄛˇ", "ㄉㄜ˙", "ㄕㄨ", "ㄓㄨㄛ" }
local S6 = { "ㄨㄛˇ", "ㄉㄜ˙", "ㄕㄨ", "ㄓㄨㄛ", "ㄧˇ", "ㄗˋ" }

-- ===== 1) typing: only the raw Zhuyin is appended, nothing is decoded, the candidate row does not change =====
do
    local total_syl, total_keys = 0, 0
    local n = 0
    for line in io.lines(cases_path) do
        local c = split(line, "\t")
        local syls = split(c[2], " ")
        if #syls <= 20 then
            local ime = newime()
            local host = new_host()
            local sigs = {}
            ime.on_change = function(m) sigs[m:bar_state().signature] = true end
            local keys = 0
            for _, syl in ipairs(syls) do
                for _, ch in ipairs(ZI.chars_of(syl)) do press(ime, host, ch); keys = keys + 1 end
                if ZI.category(ZI.chars_of(syl)[#ZI.chars_of(syl)]) ~= 4 then press(ime, host, " "); keys = keys + 1 end
            end
            check(host.text() == E(raw_of(syls)), "typing: input box content: " .. host.text())
            check(host.dels == 0, "typing never deletes (canonical order)")
            check(host.renders <= (INLINE and keys or 0), "input-box refreshes while typing: " .. host.renders)
            local st = ime:bar_state()
            check(st.mode == "typing" and st.can_convert and #st.chips == 0, "bar: typing, candidate cells left empty")
            check(st.strip == table.concat(syls, " "), "bar strip = the whole typed zhuyin in one string: " .. st.strip)
            total_syl, total_keys = total_syl + #syls, total_keys + keys
            n = n + 1
            if n >= limit then break end
        end
    end
    print(string.format("[1] typed %d sentences (%d syllables, %d key presses): no decoding while typing; input-box refreshes %s", n, total_syl, total_keys, INLINE and "<= 1 per key" or "= 0"))
end

-- ===== 2) convert: Space -> selecting, one redraw; text = [first word] + rest of the best path =====
do
    local ime, host = typed(S4)
    local before = host.renders
    local conv = art:convert(S4)
    press(ime, host, " ")
    check(ime.selecting, "space converts")
    check(host.renders == before + 1, "convert = exactly one input-box refresh")
    check(host.text() == expect_selecting("", conv.segments), "convert text: " .. host.text())
    check(segtext(conv.segments) == art:decode(S4), "best path == decode()")
    local st = ime:bar_state()
    check(st.mode == "selecting" and #st.chips == 5 and st.chips[1].item.text == conv.segments[1].text, "bar shows candidates of the current word, current word first")
end

-- ===== 3) Space / Right advance word by word: after the last word the sentence is committed; the text equals the best sentence =====
do
    local same, tot = 0, 0
    local n = 0
    for line in io.lines(cases_path) do
        local c = split(line, "\t")
        local syls = split(c[2], " ")
        if #syls >= 2 and #syls <= 16 then
            local ime, host = typed(syls)
            press(ime, host, " ")
            local guard = 0
            while ime.selecting and guard < 40 do
                guard = guard + 1
                local want_fixed = ime:fixed_text()
                check(host.text():sub(1, #want_fixed) == want_fixed, "fixed prefix untouched")
                press(ime, host, " ")
            end
            check(not ime.selecting and not ime:composing(), "auto-finished after the last word")
            check(not host.text():find("【", 1, true), "no markers after finishing")
            tot = tot + 1
            if host.text() == art:decode(syls) then same = same + 1 end
            n = n + 1
            if n >= 150 then break end
        end
    end
    check(same / tot >= 0.97, string.format("advancing along best path equals decode(): %d/%d", same, tot))
    print(string.format("[3] walked %d sentences forward word-by-word: %d identical to one-shot decode", tot, same))
end

-- ===== 4) Enter: convert and commit the best sentence directly (identical to a single decode) =====
do
    local n = 0
    for line in io.lines(cases_path) do
        local c = split(line, "\t")
        local syls = split(c[2], " ")
        if #syls <= 20 then
            local ime, host = typed(syls)
            local before = host.renders
            press(ime, host, "\n")
            check(host.text() == art:decode(syls) and not ime:composing(), "Enter: best sentence committed")
            check(host.renders - before <= 1, "Enter = one refresh")
            n = n + 1
            if n >= 150 then break end
        end
    end
end

-- ===== 5) tapping candidates (random): confirmed text is never changed; the rest is decoded again with the new context; the sentence is committed at the end =====
do
    math.randomseed(20261219)
    local walks, picks = 0, 0
    for line in io.lines(cases_path) do
        local c = split(line, "\t")
        local syls = split(c[2], " ")
        if #syls >= 3 and #syls <= 14 then
            local ime, host = typed(syls)
            press(ime, host, " ")
            local chosen = {}
            local guard = 0
            while ime.selecting and guard < 30 do
                guard = guard + 1
                local before = host.renders
                local pick = math.random(1, math.min(#ime.items, 8))
                local item = ime.items[pick]
                local consumed_before = ime.consumed
                chosen[#chosen + 1] = item.text
                ime:choose(host, pick)
                picks = picks + 1
                check(host.renders - before == 1, "one refresh per selection, got " .. (host.renders - before))
                if ime.selecting then
                    local rest = {}
                    for i = consumed_before + item.k + 1, #syls do rest[#rest + 1] = syls[i] end
                    local conv = art:convert(rest, { prev = item.wid })
                    local fixed = table.concat(chosen)
                    check(host.text() == expect_selecting(fixed, conv.segments),
                        string.format("after choose: %q vs %q", host.text(), expect_selecting(fixed, conv.segments)))
                end
            end
            check(host.text() == table.concat(chosen), "final text == chosen words in order: " .. host.text())
            walks = walks + 1
            if walks >= 150 then break end
        end
    end
    print(string.format("[5] random touch-selection: %d sentences, %d picks", walks, picks))
end

-- ===== 6) going back: Left / Backspace =====
do
    local S6 = { "ㄨㄛˇ", "ㄉㄜ˙", "ㄕㄨ", "ㄓㄨㄛ", "ㄧˇ", "ㄗˋ" } -- the best path has 4 words: 我的 書桌 已 自
    check(#art:convert(S6).segments >= 3, "S6 has at least 3 words")
    local ime, host = typed(S6)
    press(ime, host, " ")
    ime:advance(host); ime:advance(host)
    check(#ime.fixed == 2 and ime.selecting, "two words fixed, still selecting")
    check(ime:arrow(host, -1) == true and #ime.fixed == 1, "← steps back one word")
    check(ime:backspace(host) == true and #ime.fixed == 0, "backspace steps back")
    check(ime:arrow(host, -1) == true and ime.selecting, "← at first word does nothing (stays selecting)")
    check(ime:backspace(host) == true and not ime.selecting, "backspace at first word returns to typing")
    check(host.text() == E(raw_of(S6)), "back to typing: " .. host.text())
    check(ime:bar_state().mode == "typing", "bar back to typing")
    check(ime:arrow(host, 1) == false and not ime:composing() and host.text() == raw_of(S6), "→ while typing commits raw and moves cursor")
end

-- ===== 7) Backspace while typing / replacement / invalid syllables =====
do
    local ime, host = typed({ "ㄨㄛˇ", "ㄉㄜ˙" })
    press(ime, host, "ㄆ"); press(ime, host, "ㄨ")
    check(host.text() == E("ㄨㄛˇㄉㄜ˙ㄆㄨ"), "pending shown raw: " .. host.text())
    check(ime:bar_state().strip == "ㄨㄛˇ ㄉㄜ˙ ㄆㄨ", "strip shows the half-typed syllable: " .. ime:bar_state().strip)
    ime:backspace(host)
    check(host.text() == E("ㄨㄛˇㄉㄜ˙ㄆ"), "one symbol removed")
    ime:backspace(host); ime:backspace(host)
    check(host.text() == E("ㄨㄛˇ"), "last syllable removed")
    ime:backspace(host)
    check(host.text() == "" and not ime:composing(), "all gone")
    check(ime:backspace(host) == false, "idle backspace passes through")
    ime = newime(); host = new_host()
    press(ime, host, "ㄅ"); press(ime, host, "ㄆ")
    check(host.text() == E("ㄆ") and ime:bar_state().strip == "ㄆ", "same-category symbol replaces")
    ime:clear(); host = new_host()
    press(ime, host, "ㄅ"); press(ime, host, "ㄩ"); press(ime, host, "ˋ")
    check(art.syl["ㄅㄩˋ"] == nil and #ime.syllables == 0 and host.text() == E("ㄅㄩ") and ime:bar_state().strip == "ㄅㄩ", "illegal syllable rejected, pending kept")
    ime:clear(); host = new_host()
    press(ime, host, "ˇ")
    check(host.text() == "" and not ime:composing(), "tone with nothing pending ignored")
end

-- ===== 8) punctuation and typing on =====
do
    local ime, host = typed({ "ㄋㄧˇ", "ㄏㄠˇ" })
    press(ime, host, "，")
    check(host.text() == "ㄋㄧˇㄏㄠˇ，" and not ime:composing(), "punct in typing: raw committed, punct inserted")
    ime, host = typed(S4)
    press(ime, host, " ")
    press(ime, host, "，")
    check(host.text() == art:decode(S4) .. "，" and ime.ctx == nil and not ime.selecting, "punct in selecting: converted text committed, ctx cleared: " .. host.text())
    -- typing Zhuyin while selecting: nothing is committed, the rest is decoded again at the end of the sentence
    ime, host = typed(S4)
    press(ime, host, " ")
    local before = host.text()
    press(ime, host, "ㄋ")
    check(ime.selecting and host.text() == before, "typing while selecting: nothing committed, box unchanged: " .. host.text())
    check(ime:bar_state().strip:sub(-3) == "ㄋ", "half-typed symbol visible in the strip: " .. ime:bar_state().strip)
    press(ime, host, "ㄧ"); press(ime, host, "ˇ")
    local S5 = { S4[1], S4[2], S4[3], S4[4], "ㄋㄧˇ" }
    check(ime.selecting and #ime.syllables == 5, "syllable appended while still selecting")
    check(host.text() == expect_selecting("", art:convert(S5).segments), "rest re-decoded with the new syllable: " .. host.text())
    -- Backspace first removes the half-typed symbol, never goes back to the previous word
    press(ime, host, "ㄏ")
    ime:backspace(host)
    check(ime.selecting and #ime.pending == 0 and #ime.fixed == 0, "backspace removes the half-typed symbol first")
    -- the sentence is committed only after all words are selected
    local guard = 0
    while ime.selecting and guard < 20 do guard = guard + 1; ime:arrow(host, 1) end
    check(host.text() == art:decode(S5) and not ime.selecting, "committed only after the last word is confirmed: " .. host.text())
    local last_wid = ime.ctx
    check(last_wid ~= nil, "ctx kept for the next sentence")
    -- after selecting one word in the middle and typing more: confirmed words stay
    ime, host = typed(S4)
    press(ime, host, " ")
    local first = ime.segs[1].text
    ime:choose(host, 1)
    press(ime, host, "ㄋ"); press(ime, host, "ㄧ"); press(ime, host, "ˇ")
    check(ime.selecting and host.text():sub(1, #first) == first and #ime.fixed == 1, "confirmed word kept when typing more: " .. host.text())
    -- half-typed Zhuyin while selecting, then the last word is confirmed: the half-typed symbol is kept for the next segment
    ime, host = typed(S4)
    press(ime, host, " ")
    press(ime, host, "ㄋ")
    guard = 0
    while ime.selecting and guard < 20 do guard = guard + 1; ime:arrow(host, 1) end
    check(host.text() == art:decode(S4) and not ime.selecting and ime:pending_string() == "ㄋ", "half-typed symbol carried over after the last word: " .. host.text())
    check(ime:bar_state().strip == "ㄋ", "strip shows the carried-over symbol")
    ime, host = typed(S4)
    press(ime, host, " ")
    ime:commit(host)
    last_wid = ime.ctx
    press(ime, host, "ㄋ"); press(ime, host, "ㄧ"); press(ime, host, "ˇ")
    press(ime, host, " ")
    local conv = art:convert({ "ㄋㄧˇ" }, { prev = last_wid })
    check(host.text() == art:decode(S4) .. expect_selecting("", conv.segments), "next conversion uses ctx: " .. host.text())
    -- tap elsewhere / newline = commit
    ime:commit(host)
    check(host.text() == art:decode(S4) .. conv.segments[1].text and not ime.selecting, "commit() while selecting accepts best path")
end

-- ===== 9) candidate row state: paging, signature dedupe =====
do
    local ime, host = typed(S4)
    local sig_calls, last = 0, nil
    ime.on_change = function(m)
        local s = m:bar_state().signature
        if s ~= last then sig_calls = sig_calls + 1; last = s end
    end
    press(ime, host, " ")
    local s1 = ime:bar_state().signature
    check(ime:bar_state().has_next == (#ime.items > 5), "has_next matches item count")
    if #ime.items > 5 then
        ime:page_next()
        check(ime:bar_state().signature ~= s1, "paging changes signature")
        check(ime:page_prev() and ime:bar_state().signature == s1, "paging back restores signature")
    end
    local before = sig_calls
    ime:notify(); ime:notify()
    check(sig_calls == before, "repeated notifications with same state do not change signature")
end

-- ===== 10) buffer limit auto-converts; fallback host without replace =====
do
    local ime, host = newime({ max_syllables = 4 }), new_host()
    for _ = 1, 4 do type_syllable(ime, host, "ㄋㄧˇ") end
    check(ime.selecting, "auto-convert at max_syllables")
    local ime2, host2 = typed(S4, { no_replace = true })
    press(ime2, host2, " ")
    ime2:advance(host2)
    local ime3, host3 = typed(S4)
    press(ime3, host3, " ")
    ime3:advance(host3)
    check(host2.text() == host3.text(), "fallback host (no replace) gives same text")
end

-- ===== 10b) candidate row "strip": whole string, syllables separated by spaces, a half-typed one appended directly; candidate cells stay blank =====
do
    local ime, host = typed(S6)
    local st = ime:bar_state()
    check(st.strip == table.concat(S6, " ") and #st.chips == 0 and st.can_convert, "whole typed zhuyin in one strip, no chips")
    press(ime, host, "ㄋ")
    check(ime:bar_state().strip == table.concat(S6, " ") .. " ㄋ", "half-typed symbol appended: " .. ime:bar_state().strip)
    press(ime, host, "ㄧ")
    check(ime:bar_state().strip:sub(-6) == "ㄋㄧ", "symbols accumulate: " .. ime:bar_state().strip)
    press(ime, host, "ˇ")
    check(ime:bar_state().strip == table.concat(S6, " ") .. " ㄋㄧˇ", "tone completes the syllable")
    local a = ime:bar_state().signature
    ime:notify()
    check(ime:bar_state().signature == a, "signature stable for the same state")
    -- selecting: strip = Zhuyin not confirmed yet; it shrinks after a word is confirmed
    press(ime, host, " ")
    local all = ime:bar_state()
    check(all.mode == "selecting" and #all.chips > 0 and all.strip == table.concat(S6, " ") .. " ㄋㄧˇ", "selecting: strip = unconfirmed zhuyin")
    local k1 = ime.segs[1].j
    ime:advance(host)
    local rest = {}
    for i = k1 + 1, #S6 do rest[#rest + 1] = S6[i] end
    rest[#rest + 1] = "ㄋㄧˇ"
    check(ime:bar_state().strip == table.concat(rest, " "), "strip shrinks after confirming a word: " .. ime:bar_state().strip)
    -- only a half-typed symbol with an empty buffer: shown, but cannot be converted
    local ime2, host2 = newime(), new_host()
    press(ime2, host2, "ㄅ")
    local s2 = ime2:bar_state()
    check(s2.mode == "typing" and s2.strip == "ㄅ" and not s2.can_convert, "half-typed only: shown, not convertible")
    ime2:backspace(host2)
    check(ime2:bar_state().mode == "idle" and ime2:bar_state().strip == "", "empty again -> idle")
    if not INLINE then
        local ime3, host3 = newime(), new_host()
        for _, x in ipairs(S4) do type_syllable(ime3, host3, x) end
        check(host3.renders == 0 and host3.text() == "", "typing never touches the input box")
        press(ime3, host3, " ")
        check(host3.renders == 1 and host3.text():find("【", 1, true) ~= nil, "convert writes once")
        ime3:backspace(host3)
        check(host3.text() == "" and ime3:bar_state().mode == "typing", "back to typing clears the converted text")
    end
end

-- ===== 10b2) Space (first tone) completes a syllable: strip and signature are unchanged -> the candidate row is not redrawn at all =====
do
    local ime, host = newime(), new_host()
    for _, c in ipairs({ "ㄏ", "ㄠ" }) do press(ime, host, c) end
    local before = ime:bar_state()
    local n = 0
    ime.on_change = function() n = n + 1 end
    press(ime, host, " ")
    local after = ime:bar_state()
    check(#ime.syllables == 1 and before.strip == after.strip and before.signature == after.signature, "space (tone 1) leaves the strip unchanged: " .. after.strip)
end

-- ===== 10c) no tone = first tone =====
do
    local ime, host = newime(), new_host()
    -- typing the next initial right after a complete syllable: the previous one automatically becomes first tone
    press(ime, host, "ㄏ"); press(ime, host, "ㄠ"); press(ime, host, "ㄋ")
    check(#ime.syllables == 1 and ime.syllables[1] == "ㄏㄠ" and ime:pending_string() == "ㄋ", "ㄏㄠ + ㄋ: first becomes tone 1, new syllable starts")
    press(ime, host, "ㄧ"); press(ime, host, "ˇ")
    check(table.concat(ime.syllables, ",") == "ㄏㄠ,ㄋㄧˇ", "next syllable completes normally")
    check(ime:bar_state().strip == "ㄏㄠ ㄋㄧˇ", "strip: " .. ime:bar_state().strip)
    press(ime, host, "\n")
    check(host.text() == art:decode({ "ㄏㄠ", "ㄋㄧˇ" }), "decoded as tone 1: " .. host.text())

    -- a medial / initial typed after a final
    ime, host = newime(), new_host()
    for _, c in ipairs({ "ㄅ", "ㄚ", "ㄅ", "ㄚ" }) do press(ime, host, c) end
    check(table.concat(ime.syllables, ",") == "ㄅㄚ" and ime:pending_string() == "ㄅㄚ", "ㄅㄚ + ㄅ: boundary after a complete syllable")

    -- a bare initial (ㄅ ...) is not a syllable yet: a symbol of the same category replaces it, it never becomes first tone automatically
    ime, host = newime(), new_host()
    press(ime, host, "ㄅ"); press(ime, host, "ㄆ")
    check(#ime.syllables == 0 and ime:pending_string() == "ㄆ", "bare ㄅ is not a syllable: ㄆ replaces it")
    -- initials such as ㄓ are syllables by themselves (zhi)
    press(ime, host, "ㄓ"); press(ime, host, "ㄕ")
    check(ime.syllables[#ime.syllables] == "ㄓ" and ime:pending_string() == "ㄕ", "ㄓ + ㄕ: ㄓ is a syllable (tone 1)")

    -- last syllable without a tone: convertible (Convert / Enter / Space)
    ime, host = newime(), new_host()
    press(ime, host, "ㄏ"); press(ime, host, "ㄠ")
    check(ime:bar_state().can_convert and ime:bar_state().strip == "ㄏㄠ", "toneless complete syllable is convertible")
    ime:convert(host)
    check(ime.selecting and #ime.syllables == 1 and ime.syllables[1] == "ㄏㄠ", "convert takes the pending syllable as tone 1")
    ime, host = newime(), new_host()
    press(ime, host, "ㄏ"); press(ime, host, "ㄠ"); press(ime, host, "\n")
    check(host.text() == art:decode({ "ㄏㄠ" }) and not ime:composing(), "Enter converts a toneless last syllable: " .. host.text())
    -- not a syllable yet (only the initial ㄅ): cannot be converted
    ime, host = newime(), new_host()
    press(ime, host, "ㄅ")
    check(not ime:bar_state().can_convert and not ime:convert(host), "bare ㄅ not convertible")
end

-- ===== 11) auto-convert after a pause =====
do
    -- fake timer: time is advanced by hand
    local now, timers = 0, {}
    local function schedule(fn, secs) local h = { fn = fn, at = now + secs }; timers[#timers + 1] = h; return h end
    local function cancel(h) for i, x in ipairs(timers) do if x == h then table.remove(timers, i); return end end end
    local function advance(dt)
        now = now + dt
        local due = {}
        for _, h in ipairs(timers) do if h.at <= now + 1e-9 then due[#due + 1] = h end end
        table.sort(due, function(a, b) return a.at < b.at end)
        for _, h in ipairs(due) do cancel(h); h.fn() end
    end
    local function mk(delay)
        timers = {}
        local ime = newime({ auto_delay = delay, schedule = schedule, cancel = cancel })
        return ime, new_host()
    end

    local ime, host = mk(0.6)
    for _, x in ipairs(S4) do type_syllable(ime, host, x) end
    check(#timers == 1, "one timer pending after typing")
    advance(0.59)
    check(not ime.selecting, "no conversion before the delay")
    advance(0.02)
    check(ime.selecting and #timers == 0, "converts after the pause")
    check(host.text() == expect_selecting("", art:convert(S4).segments), "auto-converted text: " .. host.text())

    -- the timer restarts on every input: no conversion while typing continues
    ime, host = mk(0.6)
    type_syllable(ime, host, S4[1]); advance(0.5)
    type_syllable(ime, host, S4[2]); advance(0.5)
    type_syllable(ime, host, S4[3]); advance(0.5)
    check(not ime.selecting, "timer restarts on every syllable")
    advance(0.11)
    check(ime.selecting and #ime.syllables == 3, "converts 0.6s after the LAST syllable")

    -- half typed (symbols pending): no timer, however long the pause
    ime, host = mk(0.6)
    type_syllable(ime, host, S4[1])
    press(ime, host, "ㄉ")
    check(#timers == 0, "no timer while a syllable is half typed")
    advance(10)
    check(not ime.selecting and host.text() == E(S4[1] .. "ㄉ"), "half-typed syllable is never auto-converted")
    press(ime, host, "ㄜ"); press(ime, host, "˙")
    check(#timers == 1, "timer armed once the syllable completes")
    -- a complete syllable without a tone: converted as first tone after a pause
    ime, host = mk(0.6)
    type_syllable(ime, host, S4[1])
    press(ime, host, "ㄏ"); press(ime, host, "ㄠ")
    check(#timers == 1, "timer armed for a complete toneless syllable")
    advance(0.7)
    check(ime.selecting and ime.syllables[#ime.syllables] == "ㄏㄠ", "pause after a toneless syllable converts it as tone 1")

    -- Backspace also restarts the timer; no timer once the buffer is empty
    ime, host = mk(0.6)
    type_syllable(ime, host, S4[1]); type_syllable(ime, host, S4[2])
    advance(0.4)
    ime:backspace(host)
    advance(0.4)
    check(not ime.selecting, "backspace restarts the timer")
    advance(0.3)
    check(ime.selecting and #ime.syllables == 1, "converts after backspace + pause")
    ime, host = mk(0.6)
    type_syllable(ime, host, S4[1]); ime:backspace(host)
    check(#timers == 0 and not ime:composing(), "no timer when buffer emptied")

    -- off (0 / nil): never converts automatically
    for _, d in ipairs({ 0, false }) do
        ime, host = mk(d)
        for _, x in ipairs(S4) do type_syllable(ime, host, x) end
        advance(60)
        check(not ime.selecting and #timers == 0, "auto-convert off: " .. tostring(d))
    end

    -- manual convert, Enter, punctuation, confirm: all cancel the timer, nothing is converted twice
    ime, host = mk(0.6)
    for _, x in ipairs(S4) do type_syllable(ime, host, x) end
    press(ime, host, " ")
    check(ime.selecting and #timers == 0, "manual convert cancels the timer")
    advance(5)
    check(host.text() == expect_selecting("", art:convert(S4).segments), "no double conversion")
    ime, host = mk(0.6)
    for _, x in ipairs(S4) do type_syllable(ime, host, x) end
    press(ime, host, "\n")
    check(#timers == 0 and host.text() == art:decode(S4), "Enter cancels the timer")
    ime, host = mk(0.6)
    for _, x in ipairs(S4) do type_syllable(ime, host, x) end
    press(ime, host, "，")
    check(#timers == 0, "punctuation cancels the timer")
    advance(5)
    check(host.text() == raw_of(S4) .. "，", "text untouched after cancelled timer: " .. host.text())
    ime, host = mk(0.6)
    for _, x in ipairs(S4) do type_syllable(ime, host, x) end
    ime:commit(host)
    advance(5)
    check(#timers == 0 and not ime.selecting and host.text() == raw_of(S4), "commit (tap elsewhere / close) cancels the timer")

    -- typing on after converting: the converted sentence is committed first, then a new string starts, which also auto-converts, with the previous word as context
    ime, host = mk(0.6)
    for _, x in ipairs(S4) do type_syllable(ime, host, x) end
    advance(0.7)
    type_syllable(ime, host, "ㄋㄧˇ")
    advance(0.7)
    check(ime.selecting, "second sentence also auto-converts")

    -- the delay may be a function (a setting takes effect at once)
    local d = 0
    ime = newime({ auto_delay = function() return d end, schedule = schedule, cancel = cancel })
    host = new_host(); timers = {}
    type_syllable(ime, host, S4[1])
    check(#timers == 0, "delay function: off")
    d = 0.5
    type_syllable(ime, host, S4[2])
    check(#timers == 1, "delay function: on after the setting changes")
end

print(string.format("checks=%d failures=%d", checks, fails))
os.exit(fails == 0 and 0 or 1)
