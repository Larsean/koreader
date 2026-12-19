--[[
zyb.lua - reads a .zyb dictionary (unigram lexicon + bigram CSR) and decodes Zhuyin to
Chinese text with a Viterbi beam search.

Plain LuaJIT (io / string / ffi only). It does not depend on KOReader, so it can be tested
with luajit on a desktop and also required from inside KOReader.

File layout (little endian):
  header (72 bytes): magic "ZYB1", u32 version, f32 lam, f32 pen, u32 n_syl, n_words, n_keys,
                     n_entries, n_pairs, then nine u32 section offsets
  sections:          syl_off, syl_blob, word_off, word_blob,
                     keys     (10-byte records: u32 seq_off, u32 ent_start, u16 ent_count; sorted by
                               syllable-id sequence),
                     seqpool, 
                     entries  (6 bytes: u32 word_id, u16 q_uni; log10 P_uni = q / 1000 - 9),
                     bi_rows  (u32 per word, plus one row for the sentence start),
                     bi_pairs (4 bytes: u24 word_id + u8 q; P_bi = 10 ^ (-q / 32))
  The score of a word is log10(lam * P_bi + (1 - lam) * P_uni) - pen.

Design notes (low-memory e-readers):
  * The dictionary is never loaded into Lua tables. Only the syllable table and the header stay
    resident; everything else is read on demand with seek/read.
  * A bigram row (all followers of one previous word) is read as one string and kept in a cache
    with a byte limit.
  * The decoding semantics, including beam pruning and tie-breaking, are identical to the
    reference Python implementation, so results can be compared sentence by sentence.

Usage:
  local zyb = require("zyb")
  local art = assert(zyb.open("zhuyin-lite.zyb"))
  print(art:decode({"ㄅㄞˋ", "ㄉㄥ"}))
  art:close()
]]

local ffi = require("ffi")
local byte, sub, concat = string.byte, string.sub, table.concat
local floor, log10 = math.floor, math.log10

local MAX_LEN = 11 -- longest lexicon entry in syllables (same as the reference decoder)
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

-- opts.cache_bytes: byte limit of the bigram row cache (default 1 MB)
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

    -- syllable table (resident): string -> id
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

-- keys[i] -> array of syllable ids, its length, and ent_start / ent_count
function Artifact:_key(i)
    local r = self:_read(self.off.keys + i * 10, 10)
    local seq_off, start, count = u32(r, 1), u32(r, 5), u16(r, 9)
    local s = self:_read(self.off.seqpool + seq_off, 1 + 2 * MAX_LEN)
    local len = byte(s, 1)
    local ids = {}
    for k = 1, len do ids[k] = u16(s, 2 * k) end
    return ids, len, start, count
end

-- Lexicographic order of the key sequence (ka, kl) against the first m ids of seq: -1 / 0 / 1.
-- A longer key that has seq as a prefix compares as 1.
local function cmp(ka, kl, seq, m)
    local n = kl < m and kl or m
    for t = 1, n do
        local a, b = ka[t], seq[t]
        if a ~= b then return a < b and -1 or 1 end
    end
    if kl < m then return -1 elseif kl > m then return 1 end
    return 0
end

-- lower_bound over keys: the first key >= seq.
-- Returns has_prefix (whether any key starts with seq), ent_start, ent_count (only on an exact
-- match) and lo (the lower bound for the next search).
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
    -- c > 0: an entry starting with seq exists only if seq is a prefix of the key
    if kl > m then
        for t = 1, m do
            if ka[t] ~= seq[t] then return false, nil, nil, lo end
        end
        return true, nil, nil, lo
    end
    return false, nil, nil, lo
end

-- Builds the candidate edges for every start position: edges[i] = { {j, word_id, p_uni}, ... }
-- (i starts at 1, j is the end position)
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

-- The bigram row of the previous word: returns (string, byte count). 4 bytes per pair: u24 word_id + u8 q.
function Artifact:_row(prev)
    local c = self.row_cache[prev]
    if c then return c.s, c.n end
    local r = self:_read(self.off.bi_rows + prev * 4, 8)
    local a, b = u32(r, 1), u32(r, 5)
    local s = (b > a) and self:_read(self.off.bi_pairs + a * 4, (b - a) * 4) or ""
    if #s > self.cache_limit then return s, b - a end -- rows that are too large are not cached
    if self.row_cache_bytes + #s > self.cache_limit then
        self.row_cache, self.row_cache_bytes = {}, 0
    end
    self.row_cache[prev] = { s = s, n = b - a }
    self.row_cache_bytes = self.row_cache_bytes + #s
    return s, b - a
end

-- Binary search for word_id in a row string; returns P_bi, or 0 if absent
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

-- Viterbi with a beam. Same semantics as the reference decoder. Returns states (used by decode /
-- candidates to backtrace).
-- opts: beam (default 32), lam, pen, prev (id of the preceding word; defaults to the sentence start
-- BOS, used to continue decoding after part of a sentence has been confirmed)
function Artifact:_viterbi(syllables, opts)
    opts = opts or {}
    local beam = opts.beam or 32
    local lam = opts.lam or self.lam
    local pen = opts.pen or self.pen
    local n = #syllables
    if n == 0 then return nil, 0 end
    local edges = self:_edges(syllables)
    local bos = self.bos

    -- states[p] (p = number of consumed syllables, 0..n): ws = word ids in insertion order;
-- sc / fi / fp are keyed by word id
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
                -- Stable sort: higher score first, ties keep insertion order (like Python's sorted)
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

-- Backtraces the whole sentence from the final word w in states[n]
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

-- Words in states[p] that end at p, best score first (ties keep insertion order). Returns an array of word ids.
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

-- Backtraces from a final word in states[n] into ordered segments { i, j, wid, text }
-- (i..j are the covered syllable positions, 1-based)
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

-- Best whole sentence (identical to the reference decoder)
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

-- The top `max` candidate sentences (duplicates by text keep only the first). Candidates come from
-- paths with different final words; the first one always equals decode().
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

-- Probability of word w given the previous word prev (default: sentence start):
-- lam * P_bigram + (1 - lam) * P_unigram
function Artifact:_word_p(prev, w, pu, lam)
    local row, rn = self:_row(prev)
    local pb = (rn > 0) and bigram_p(row, rn, w) or 0.0
    return lam * pb + (1.0 - lam) * pu
end

-- Prefix candidate list (legacy API, superseded by convert()). Each item is { text, k, wid }:
-- k = how many leading syllables the candidate consumes, wid = its last word (the context for the
-- next decode).
-- Order: long to short (k = n .. 1); for each k, first the best path covering exactly the first k
-- syllables, then lexicon words with exactly those k syllables.
-- opts: prev, per_k (max items per k, default 3), max_items (default 48), max_full (max whole-sentence
-- candidates, default 4)
-- Returns { items = {...}, full = { whole-sentence candidate strings... } }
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
                -- whole sentences: the best one plus others with a different final word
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
                -- lexicon words with exactly k syllables, ordered by probability (given the context)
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

-- Used for word-by-word selection. Converts the whole syllable string given the context opts.prev:
--   segments = the best path split into words, in order (empty if nothing could be decoded)
--   items    = candidates { text, k, wid } for the FIRST segment (k = syllables consumed):
--              the first item is the first word of the best path, followed by the others ordered
--              by syllable count (descending) and then probability (descending).
-- opts: prev, per_span (max items per length, default 8), max_items (default 40)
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

-- Preview while a syllable is half typed (legacy API, unused by the keyboard): base is a syllable
-- without tone (e.g. "ㄋㄧ"); lists the single characters under every tone, ordered by probability
-- (given the context). Each item is { text, k = 0, wid, syl }.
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
