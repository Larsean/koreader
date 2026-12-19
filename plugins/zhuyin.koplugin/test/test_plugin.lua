-- Plugin registration test: main.lua registers the Zhuyin keyboard with KOReader (fake modules, not a real KOReader).
-- Usage: luajit plugins/zhuyin.koplugin/test/test_plugin.lua
local here = arg[0]:match("^(.*)/[^/]*$") or "."
local root = here .. "/.."
local fails, checks = 0, 0
local function check(cond, msg)
    checks = checks + 1
    if not cond then fails = fails + 1; print("FAIL: " .. msg) end
end

local VK = { lang_to_keyboard_layout = { en = "en_keyboard" }, lang_has_submenu = {} }
local Language = { language_names = {} }
local Widget = {}
function Widget:extend(t) t = t or {}; t.__index = t; return setmetatable(t, { __index = self }) end
package.preload["ui/language"] = function() return Language end
package.preload["ui/widget/virtualkeyboard"] = function() return VK end
package.preload["ui/widget/container/widgetcontainer"] = function() return Widget end
package.preload["logger"] = function() return { dbg = function() end, info = function() end, warn = function() end } end

local plugin = dofile(root .. "/main.lua")
check(type(plugin) == "table" and plugin.name == "zhuyin", "main.lua returns the plugin class")
check(plugin.is_doc_only == false, "usable outside documents (file manager text inputs)")
check(type(plugin.init) == "function", "plugin class can be instantiated")
check(VK.lang_to_keyboard_layout.zh_zy == "zh_zhuyin_keyboard", "layout registered")
check(VK.lang_has_submenu.zh_zy == true, "layout has a settings submenu")
check(Language.language_names.zh_zy ~= nil, "layout has a display name")
check(VK.lang_to_keyboard_layout.en == "en_keyboard", "existing layouts untouched")

-- The keyboard layout module is served from this plugin's folder (preload), not from KOReader's frontend/
local loader = package.preload["ui/data/keyboardlayouts/zh_zhuyin_keyboard"]
check(type(loader) == "function", "layout module served via package.preload")
local loaded_path
local real_dofile = dofile
rawset(_G, "dofile", function(p) loaded_path = p; return "layout" end)
local mod = loader()
rawset(_G, "dofile", real_dofile)
check(mod == "layout" and loaded_path == root .. "/zh_zhuyin_keyboard.lua", "preload loads the file inside the plugin folder: " .. tostring(loaded_path))

-- all files are present
for _, f in ipairs({ "_meta.lua", "main.lua", "zyb.lua", "zhuyin_ime.lua", "zh_zhuyin_keyboard.lua", "zhuyin_bench.lua", "bench_cases.tsv" }) do
    local h = io.open(root .. "/" .. f, "r")
    check(h ~= nil, "plugin file present: " .. f)
    if h then h:close() end
end

print(string.format("checks=%d failures=%d", checks, fails))
os.exit(fails == 0 and 0 or 1)
