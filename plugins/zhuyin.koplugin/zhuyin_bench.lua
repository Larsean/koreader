--[[
zhuyin_bench.lua - decode speed benchmark (shared by desktop and device).
Replays real usage: convert a whole sentence once, then re-decode the remaining syllables after
every confirmed word, and time each call. clock() must return wall-clock time in milliseconds.
]]
local M = {}
local unpack_ = table.unpack or unpack -- LuaJIT usually has unpack; table.unpack only exists in 5.2-compatible mode

local function percentile(sorted, p)
    if #sorted == 0 then return 0 end
    local i = math.max(1, math.min(#sorted, math.ceil(#sorted * p)))
    return sorted[i]
end

-- cases_path: one sentence per line, syllables separated by spaces.
-- Simulates real use: convert the whole string once, then after each confirmed word re-decode
-- the remaining syllables using that word as context, until the end.
function M.run(art, cases_path, clock)
    local sentences = {}
    for line in io.lines(cases_path) do
        local syls = {}
        for s in line:gmatch("%S+") do syls[#syls + 1] = s end
        if #syls > 0 then sentences[#sentences + 1] = syls end
    end
    collectgarbage()
    local kb0 = collectgarbage("count")
    local reads0 = art.io_reads
    local full_calls, step_calls, n_calls, n_words = {}, {}, 0, 0
    local t_all = clock()
    for _, syls in ipairs(sentences) do
        local rest, prev, first = syls, nil, true
        while #rest > 0 do
            local t0 = clock()
            local r = art:convert(rest, { prev = prev })
            local dt = clock() - t0
            n_calls = n_calls + 1
            if first then full_calls[#full_calls + 1] = dt else step_calls[#step_calls + 1] = dt end
            first = false
            local seg = r.segments[1]
            if not seg then break end
            n_words = n_words + 1
            prev = seg.wid
            local nxt = {}
            for i = seg.j + 1, #rest do nxt[#nxt + 1] = rest[i] end
            assert(#nxt < #rest, "benchmark made no progress")
            rest = nxt
        end
    end
    local total = clock() - t_all
    table.sort(full_calls)
    table.sort(step_calls)
    local function avg(t)
        local sum = 0
        for _, v in ipairs(t) do sum = sum + v end
        return sum / math.max(1, #t)
    end
    return {
        sentences = #sentences,
        calls = n_calls,
        words = n_words,
        full_avg_ms = avg(full_calls),
        full_p50_ms = percentile(full_calls, 0.5),
        full_p95_ms = percentile(full_calls, 0.95),
        full_max_ms = full_calls[#full_calls] or 0,
        step_avg_ms = avg(step_calls),
        step_p95_ms = percentile(step_calls, 0.95),
        step_max_ms = step_calls[#step_calls] or 0,
        total_s = total / 1000,
        io_reads_per_call = (art.io_reads - reads0) / math.max(1, n_calls),
        lua_kb = collectgarbage("count"),
        lua_kb_growth = collectgarbage("count") - kb0,
    }
end

function M.format(r, extra)
    local lines = {
        string.format("%d sentences, %d words, %d convert() calls", r.sentences, r.words, r.calls),
        string.format("convert whole sentence: avg %.1f ms, p50 %.1f, p95 %.1f, max %.1f", r.full_avg_ms, r.full_p50_ms, r.full_p95_ms, r.full_max_ms),
        string.format("re-convert after each word: avg %.1f ms, p95 %.1f, max %.1f", r.step_avg_ms, r.step_p95_ms, r.step_max_ms),
        string.format("file reads/call: %.0f   total: %.1f s", r.io_reads_per_call, r.total_s),
    }
    if extra then for _, l in ipairs(extra) do lines[#lines + 1] = l end end
    return table.concat(lines, "\n")
end

return M
