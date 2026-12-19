-- Consistency test: the Lua decode result must be identical to the reference Python decoder.
-- Usage: luajit plugins/zhuyin.koplugin/test/test_zyb.lua dist/zhuyin-lite.zyb data/lua_cases_lite.tsv [max sentences]
local here = arg[0]:match("^(.*)/[^/]*$") or "."
package.path = here .. "/?.lua;" .. here .. "/../?.lua;" .. package.path -- the tests are in test/, the modules under test one level up
local zyb = require("zyb")

local art_path, cases_path, limit = arg[1], arg[2], tonumber(arg[3] or "0")
local art = assert(zyb.open(art_path))
print(string.format("opened %s: %d bytes, words=%d keys=%d pairs=%d lam=%.3f pen=%.3f",
    art_path, art.size, art.n_words, art.n_keys, art.n_pairs, art.lam, art.pen))

local function split(s, sep)
    local t = {}
    for piece in (s .. sep):gmatch("(.-)" .. sep) do t[#t + 1] = piece end
    return t
end

local n, same, diff, ok_chars, tot_chars, exact = 0, 0, 0, 0, 0, 0
local by_set = {}
local shown = 0
local t0 = os.clock()
for line in io.lines(cases_path) do
    local c = split(line, "\t")
    local set, syls, gold, py = c[1], split(c[2], " "), c[3], c[4]
    local out = art:decode(syls)
    n = n + 1
    if out == py then same = same + 1 else
        diff = diff + 1
        if shown < 8 then
            shown = shown + 1
            print("DIFF", set, "\n  gold:", gold, "\n  py:  ", py, "\n  lua: ", out)
        end
    end
    local s = by_set[set] or { n = 0, exact = 0 }
    by_set[set] = s
    s.n = s.n + 1
    if out == gold then s.exact = s.exact + 1 end
    if limit > 0 and n >= limit then break end
end
local dt = os.clock() - t0
print(string.format("cases=%d  identical_to_python=%d  different=%d  (%.1f ms/sentence, %d io reads/sentence)",
    n, same, diff, dt / n * 1000, art.io_reads / n))
for set, s in pairs(by_set) do
    print(string.format("  %-6s sent_exact vs gold = %.4f  (%d sentences)", set, s.exact / s.n, s.n))
end
print(string.format("lua memory after run: %.1f MB", collectgarbage("count") / 1024))
os.exit(diff == 0 and 0 or 1)
