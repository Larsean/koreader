--[[
zyb.lua — 讀取 .zyb(unigram 詞典 + bigram CSR)並做注音 → 漢字的 Viterbi 解碼。

純 LuaJIT(只用 io / string / ffi),不依賴 KOReader,所以能在電腦上用 luajit 直接測,
也能在 KOReader 裡 require。檔案格式見 src/zhuyin_freq/artifact.py 檔頭。

設計重點(Kobo Forma 只有 512MB RAM):
  * 不把詞典載進 Lua table。只常駐「音節表」與標頭;其餘全部 seek/read 按需讀取。
  * bigram 以「前詞的一整列」為單位讀進字串,放進有位元組上限的快取。
  * 解碼語意要與 Python 的 Artifact.decode 完全一致(含 beam 取捨與平手時的順序)。

用法:
  local zyb = require("zyb")
  local art = assert(zyb.open("zhuyin-lite.zyb"))
  print(art:decode({"ㄅㄞˋ", "ㄉㄥ"}))
  art:close()
]]

local ffi = require("ffi")
local byte, sub, concat = string.byte, string.sub, table.concat
local floor, log10 = math.floor, math.log10

local MAX_LEN = 11 -- 單一詞條最長音節數(與 Python decoder.MAX_LEN 相同)
local Q_UNI_OFFSET, Q_UNI_SCALE, Q_BI_SCALE = 9.0, 1000.0, 32.0
local HEADER_SIZE = 72
local SECTIONS = { "syl_off", "syl_blob", "word_off", "word_blob", "keys", "seqpool", "entries", "bi_rows", "bi_pairs" }

local function u16(s, p)
    local a, b = byte(s, p, p + 1)
    return a + b * 256
end
local function u32(s, p)
    local a, b, c, d = byte(s, p, p + 3)
    return a + b * 256 + c * 65536 + d * 16777216
end
local function u24(s, p)
    local a, b, c = byte(s, p, p + 2)
    return a + b * 256 + c * 65536
end

local f32buf = ffi.new("uint8_t[4]")
local f32ptr = ffi.cast("float*", f32buf)
local function f32(s, p)
    for k = 0, 3 do f32buf[k] = byte(s, p + k) end
    return f32ptr[0]
end

local Artifact = {}
Artifact.__index = Artifact

local M = {}

-- opts.cache_bytes: bigram 列快取上限(預設 1MB)
function M.open(path, opts)
    opts = opts or {}
    local fh, err = io.open(path, "rb")
    if not fh then return nil, err end
    local self = setmetatable({ f = fh, path = path }, Artifact)
    self.size = fh:seek("end")
    fh:seek("set", 0)
    local h = fh:read(HEADER_SIZE)
    if not h or #h < HEADER_SIZE or sub(h, 1, 4) ~= "ZYB1" then
        fh:close()
        return nil, "not a ZYB1 file"
    end
    self.lam, self.pen = f32(h, 9), f32(h, 13)
    self.n_syl, self.n_words, self.n_keys = u32(h, 17), u32(h, 21), u32(h, 25)
    self.n_entries, self.n_pairs = u32(h, 29), u32(h, 33)
    local off = {}
    for i, name in ipairs(SECTIONS) do off[name] = u32(h, 37 + (i - 1) * 4) end
    self.off = off
    self.bos = self.n_words

    -- 音節表(常駐):字串 -> id
    fh:seek("set", off.syl_off)
    local so = fh:read((self.n_syl + 1) * 4)
    fh:seek("set", off.syl_blob)
    local sb = fh:read(u32(so, self.n_syl * 4 + 1))
    local syl = {}
    for i = 0, self.n_syl - 1 do
        syl[sub(sb, u32(so, i * 4 + 1) + 1, u32(so, i * 4 + 5))] = i
    end
    self.syl = syl

    self.row_cache, self.row_cache_bytes = {}, 0
    self.cache_limit = opts.cache_bytes or (1024 * 1024)
    self.io_reads = 0
    return self
end

function Artifact:close()
    if self.f then
        self.f:close()
        self.f = nil
    end
end

function Artifact:_read(pos, n)
    self.io_reads = self.io_reads + 1
    self.f:seek("set", pos)
    return self.f:read(n)
end

function Artifact:word(id)
    local o = self.off
    local r = self:_read(o.word_off + id * 4, 8)
    local a, b = u32(r, 1), u32(r, 5)
    return self:_read(o.word_blob + a, b - a)
end

-- keys[i] -> 序列 ids 陣列與長度,以及 ent_start / ent_count
function Artifact:_key(i)
    local r = self:_read(self.off.keys + i * 10, 10)
    local seq_off, start, count = u32(r, 1), u32(r, 5), u16(r, 9)
    local s = self:_read(self.off.seqpool + seq_off, 1 + 2 * MAX_LEN)
    local len = byte(s, 1)
    local ids = {}
    for k = 1, len do ids[k] = u16(s, 2 * k) end
    return ids, len, start, count
end

-- key 序列(ka,kl)相對 seq(前 m 個)的字典序:-1 / 0 / 1。key 較長且以 seq 為前綴時為 1。
local function cmp(ka, kl, seq, m)
    local n = kl < m and kl or m
    for t = 1, n do
        local a, b = ka[t], seq[t]
        if a ~= b then return a < b and -1 or 1 end
    end
    if kl < m then return -1 elseif kl > m then return 1 end
    return 0
end

-- keys 上的 lower_bound:第一個 >= seq 的 key。
-- 回傳 has_prefix(是否存在以 seq 為前綴的 key)、ent_start、ent_count(僅完全相等時)、lo(下一次搜尋的下界)
function Artifact:_find(seq, m, lo)
    local hi = self.n_keys
    lo = lo or 0
    while lo < hi do
        local mid = floor((lo + hi) / 2)
        local ka, kl = self:_key(mid)
        if cmp(ka, kl, seq, m) < 0 then lo = mid + 1 else hi = mid end
    end
    if lo >= self.n_keys then return false, nil, nil, lo end
    local ka, kl, start, count = self:_key(lo)
    local c = cmp(ka, kl, seq, m)
    if c == 0 then return true, start, count, lo end
    -- c > 0:只有「seq 是 key 的前綴」才算存在以 seq 開頭的詞條
    if kl > m then
        for t = 1, m do
            if ka[t] ~= seq[t] then return false, nil, nil, lo end
        end
        return true, nil, nil, lo
    end
    return false, nil, nil, lo
end

-- 從音節陣列建出每個起點的候選邊:edges[i] = { {j, word_id, p_uni}, ... }(i 從 1 起,j 為結束位置)
function Artifact:_edges(syllables)
    local n = #syllables
    local ids = {}
    for i = 1, n do ids[i] = self.syl[syllables[i]] or -1 end
    local edges = {}
    for i = 1, n do
        local list = {}
        edges[i] = list
        local seq, lo = {}, 0
        local last = i + MAX_LEN - 1
        if last > n then last = n end
        for j = i, last do
            local id = ids[j]
            if id < 0 then break end
            seq[#seq + 1] = id
            local has_prefix, start, count
            has_prefix, start, count, lo = self:_find(seq, #seq, lo)
            if not has_prefix then break end
            if start then
                local blob = self:_read(self.off.entries + start * 6, count * 6)
                for e = 0, count - 1 do
                    local q = u16(blob, e * 6 + 5)
                    list[#list + 1] = { j, u32(blob, e * 6 + 1), 10 ^ (q / Q_UNI_SCALE - Q_UNI_OFFSET) }
                end
            end
        end
    end
    return edges
end

-- 前詞 prev 的 bigram 列:回傳 (字串, 對數)。每對 4 bytes:u24 word_id + u8 q。
function Artifact:_row(prev)
    local c = self.row_cache[prev]
    if c then return c.s, c.n end
    local r = self:_read(self.off.bi_rows + prev * 4, 8)
    local a, b = u32(r, 1), u32(r, 5)
    local s = (b > a) and self:_read(self.off.bi_pairs + a * 4, (b - a) * 4) or ""
    if #s > self.cache_limit then return s, b - a end -- 太大的列不快取
    if self.row_cache_bytes + #s > self.cache_limit then
        self.row_cache, self.row_cache_bytes = {}, 0
    end
    self.row_cache[prev] = { s = s, n = b - a }
    self.row_cache_bytes = self.row_cache_bytes + #s
    return s, b - a
end

-- 在列字串中二分搜尋 word_id,回傳 P_bi;找不到回 0
local function bigram_p(s, n, w)
    local lo, hi = 0, n - 1
    while lo <= hi do
        local mid = floor((lo + hi) / 2)
        local p = mid * 4 + 1
        local id = u24(s, p)
        if id == w then
            return 10 ^ (-byte(s, p + 3) / Q_BI_SCALE)
        elseif id < w then
            lo = mid + 1
        else
            hi = mid - 1
        end
    end
    return 0.0
end

-- Viterbi + beam。語意與 Python Artifact.decode 相同。回傳 states(供 decode / candidates 回溯)。
-- opts: beam(預設 32)、lam、pen、prev(前文詞 id;預設句首 BOS,用於確認部分句子後接著解碼)
function Artifact:_viterbi(syllables, opts)
    opts = opts or {}
    local beam = opts.beam or 32
    local lam = opts.lam or self.lam
    local pen = opts.pen or self.pen
    local n = #syllables
    if n == 0 then return nil, 0 end
    local edges = self:_edges(syllables)
    local bos = self.bos

    -- states[p](p = 已消耗的音節數 0..n):ws 依插入順序的詞 id;sc/fi/fp 以詞 id 為鍵
    local states = {}
    for p = 0, n do states[p] = { ws = {}, sc = {}, fi = {}, fp = {} } end
    local s0 = states[0]
    local start = opts.prev or bos
    s0.ws[1], s0.sc[start], s0.fi[start], s0.fp[start] = start, 0.0, -1, -1

    for i = 0, n - 1 do
        local st = states[i]
        local ws = st.ws
        if #ws > 0 then
            local order = ws
            if #ws > beam then
                -- 穩定排序:分數高者優先,平手維持插入順序(與 Python sorted 相同)
                local pos = {}
                for k = 1, #ws do pos[ws[k]] = k end
                order = {}
                for k = 1, #ws do order[k] = ws[k] end
                local sc = st.sc
                table.sort(order, function(a, b)
                    local sa, sb = sc[a], sc[b]
                    if sa ~= sb then return sa > sb end
                    return pos[a] < pos[b]
                end)
            end
            local top = #order < beam and #order or beam
            local elist = edges[i + 1]
            for k = 1, top do
                local pw = order[k]
                local ps = st.sc[pw]
                local row, rn = self:_row(pw)
                for e = 1, #elist do
                    local ed = elist[e]
                    local j, w, pu = ed[1], ed[2], ed[3]
                    local pb = (rn > 0) and bigram_p(row, rn, w) or 0.0
                    local s = ps + log10(lam * pb + (1.0 - lam) * pu) - pen
                    local tj = states[j]
                    local cur = tj.sc[w]
                    if cur == nil then
                        tj.ws[#tj.ws + 1] = w
                        tj.sc[w], tj.fi[w], tj.fp[w] = s, i, pw
                    elseif s > cur then
                        tj.sc[w], tj.fi[w], tj.fp[w] = s, i, pw
                    end
                end
            end
        end
    end

    return states, n, edges
end

-- 從 states[n] 中的終點詞 w 回溯出整句
function Artifact:_backtrace(states, n, w)
    local out, j = {}, n
    while j > 0 do
        local st = states[j]
        out[#out + 1] = self:word(w)
        j, w = st.fi[w], st.fp[w]
    end
    local res = {}
    for k = #out, 1, -1 do res[#res + 1] = out[k] end
    return concat(res)
end

-- states[p] 中以 p 結尾的詞,依分數由高到低(平手維持插入順序)。回傳詞 id 陣列。
local function ranked_ends(st)
    local ws, sc, pos = {}, st.sc, {}
    for k = 1, #st.ws do
        ws[k] = st.ws[k]
        pos[ws[k]] = k
    end
    table.sort(ws, function(a, b)
        if sc[a] ~= sc[b] then return sc[a] > sc[b] end
        return pos[a] < pos[b]
    end)
    return ws
end

-- 從 states[n] 的終點詞回溯,得到依序的詞段 { i, j, wid, text }(i..j 為涵蓋的音節位置,1 起算)
function Artifact:_segments(states, n, w)
    local out, j = {}, n
    while j > 0 do
        local st = states[j]
        local i0, pw = st.fi[w], st.fp[w]
        out[#out + 1] = { i = i0 + 1, j = j, wid = w, text = self:word(w) }
        j, w = i0, pw
    end
    local res = {}
    for k = #out, 1, -1 do res[#res + 1] = out[k] end
    return res
end

-- 最佳整句(與 Python Artifact.decode 完全相同)
function Artifact:decode(syllables, opts)
    local states, n = self:_viterbi(syllables, opts)
    if not states then return "" end
    local last = states[n]
    if #last.ws == 0 then return "" end
    local best, best_s = nil, nil
    for k = 1, #last.ws do
        local w = last.ws[k]
        local s = last.sc[w]
        if best_s == nil or s > best_s then best, best_s = w, s end
    end
    return self:_backtrace(states, n, best)
end

-- 前 max 名候選整句(字串相同者只留第一個)。候選來自「結尾詞不同」的路徑,第 1 名一定等於 decode()。
function Artifact:candidates(syllables, max, opts)
    local states, n = self:_viterbi(syllables, opts)
    if not states then return {} end
    local ws = ranked_ends(states[n])
    local res, seen = {}, {}
    for k = 1, #ws do
        local str = self:_backtrace(states, n, ws[k])
        if not seen[str] then
            seen[str] = true
            res[#res + 1] = str
            if #res >= (max or 8) then break end
        end
    end
    return res
end

-- 以前文詞 prev(預設句首)為條件,詞 w 的機率:lam * P_bigram + (1-lam) * P_unigram
function Artifact:_word_p(prev, w, pu, lam)
    local row, rn = self:_row(prev)
    local pb = (rn > 0) and bigram_p(row, rn, w) or 0.0
    return lam * pb + (1.0 - lam) * pu
end

-- 觸控選字用的候選清單。每項 { text, k, wid }:k = 這個候選吃掉前幾個音節,wid = 它的最後一個詞(當下一次解碼的前文)。
-- 順序:由長到短(k = n .. 1);每個 k 先放「剛好涵蓋前 k 個音節的最佳路徑」,再放詞典裡恰好這 k 個音節的詞。
-- opts: prev、per_k(每個 k 最多幾項,預設 3)、max_items(預設 48)、max_full(整句候選上限,預設 4)
-- 回傳 { items = {...}, full = { 整句候選字串... } }
function Artifact:analyze(syllables, opts)
    opts = opts or {}
    local states, n, edges = self:_viterbi(syllables, opts)
    if not states then return { items = {}, full = {} } end
    local lam = opts.lam or self.lam
    local prev = opts.prev or self.bos
    local per_k = opts.per_k or 3
    local max_items = opts.max_items or 48
    local max_full = opts.max_full or 4
    local items, seen, full = {}, {}, {}
    local function add(text, k, wid)
        if text ~= "" and not seen[text] and #items < max_items then
            seen[text] = true
            items[#items + 1] = { text = text, k = k, wid = wid }
            return true
        end
    end
    for k = n, 1, -1 do
        local st = states[k]
        if #st.ws > 0 then
            local ends = ranked_ends(st)
            local added = 0
            if k == n then
                -- 整句:最佳 + 結尾詞不同的其他整句
                for e = 1, #ends do
                    local str = self:_backtrace(states, n, ends[e])
                    if add(str, n, ends[e]) then
                        full[#full + 1] = str
                        added = added + 1
                        if added >= max_full then break end
                    end
                end
            else
                if add(self:_backtrace(states, k, ends[1]), k, ends[1]) then added = 1 end
                -- 詞典中恰好 k 個音節的詞,依(含前文的)機率排序
                local words = {}
                for _, ed in ipairs(edges[1]) do
                    if ed[1] == k then words[#words + 1] = { ed[2], self:_word_p(prev, ed[2], ed[3], lam) } end
                end
                table.sort(words, function(a, b) return a[2] > b[2] end)
                for i = 1, #words do
                    if added >= per_k then break end
                    if add(self:word(words[i][1]), k, words[i][1]) then added = added + 1 end
                end
            end
        end
    end
    return { items = items, full = full }
end

-- 逐詞選字用。以前文 opts.prev 為條件,對整串音節做轉換:
--   segments = 最佳路徑拆成的詞段(依序,可能為空表示解不出來)
--   items    = 「第一個詞段」的候選 { text, k, wid }(k = 吃掉幾個音節):
--              第一項是最佳路徑的第一個詞,其後依「音節數由多到少、機率由高到低」排列。
-- opts: prev、per_span(每種長度最多幾項,預設 8)、max_items(預設 40)
function Artifact:convert(syllables, opts)
    opts = opts or {}
    local states, n, edges = self:_viterbi(syllables, opts)
    if not states then return { segments = {}, items = {} } end
    local last = states[n]
    if #last.ws == 0 then return { segments = {}, items = {} } end
    local best, best_s = nil, nil
    for k = 1, #last.ws do
        local w = last.ws[k]
        if best_s == nil or last.sc[w] > best_s then best, best_s = w, last.sc[w] end
    end
    local segments = self:_segments(states, n, best)
    local lam = opts.lam or self.lam
    local prev = opts.prev or self.bos
    local per_span = opts.per_span or 8
    local max_items = opts.max_items or 40
    local items, seen = {}, {}
    local function add(text, k, wid)
        if text ~= "" and not seen[text] and #items < max_items then
            seen[text] = true
            items[#items + 1] = { text = text, k = k, wid = wid }
            return true
        end
    end
    local first = segments[1]
    add(first.text, first.j, first.wid)
    local by_span = {}
    for _, ed in ipairs(edges[1]) do
        local list = by_span[ed[1]]
        if not list then list = {}; by_span[ed[1]] = list end
        list[#list + 1] = { ed[2], self:_word_p(prev, ed[2], ed[3], lam) }
    end
    for span = n, 1, -1 do
        local list = by_span[span]
        if list then
            table.sort(list, function(a, b) return a[2] > b[2] end)
            for i = 1, math.min(#list, per_span) do add(self:word(list[i][1]), span, list[i][1]) end
        end
    end
    return { segments = segments, items = items }
end

local TONE_VARIANTS = { "", "ˊ", "ˇ", "ˋ", "˙" }

-- 打到一半(還沒按聲調)時的預覽:base 是不含聲調的音節(例如 "ㄋㄧ"),列出所有聲調下的單字,
-- 依(含前文的)機率排序。每項 { text, k = 0, wid, syl }。
function Artifact:single_words(base, opts)
    opts = opts or {}
    local lam = opts.lam or self.lam
    local prev = opts.prev or self.bos
    local found = {}
    for _, tone in ipairs(TONE_VARIANTS) do
        local syl = base .. tone
        local id = self.syl[syl]
        if id then
            local has_prefix, start, count = self:_find({ id }, 1, 0)
            if has_prefix and start then
                local blob = self:_read(self.off.entries + start * 6, count * 6)
                for e = 0, count - 1 do
                    local q = u16(blob, e * 6 + 5)
                    local w = u32(blob, e * 6 + 1)
                    found[#found + 1] = { w = w, syl = syl, p = self:_word_p(prev, w, 10 ^ (q / Q_UNI_SCALE - Q_UNI_OFFSET), lam) }
                end
            end
        end
    end
    table.sort(found, function(a, b) return a.p > b.p end)
    local items, seen = {}, {}
    for i = 1, #found do
        if #items >= (opts.max or 20) then break end
        local text = self:word(found[i].w)
        if not seen[text] then
            seen[text] = true
            items[#items + 1] = { text = text, k = 0, wid = found[i].w, syl = found[i].syl }
        end
    end
    return items
end

return M
