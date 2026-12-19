--[[--
Zhuyin keyboard plugin.

Registers a Zhuyin (Bopomofo, standard Dachen layout) virtual keyboard layout. The layout module
(zh_zhuyin_keyboard.lua) does the actual work; this file only makes KOReader aware of it, without
touching any core file. Disabling the plugin removes the layout again.
--]]--

local Language = require("ui/language")
local VirtualKeyboard = require("ui/widget/virtualkeyboard")
local WidgetContainer = require("ui/widget/container/widgetcontainer")
local logger = require("logger")

local LANG = "zh_zy"
local MODULE = "zh_zhuyin_keyboard"
local root = (debug.getinfo(1, "S").source or ""):match("^@(.*)/[^/]*$") or "."

-- The keyboard layout is looked up as "ui/data/keyboardlayouts/<module>"; serve it from this plugin.
package.preload["ui/data/keyboardlayouts/" .. MODULE] = function()
    return dofile(root .. "/" .. MODULE .. ".lua")
end
VirtualKeyboard.lang_to_keyboard_layout[LANG] = MODULE
VirtualKeyboard.lang_has_submenu[LANG] = true -- per-layout settings (auto-convert delay, etc.)
Language.language_names[LANG] = "注音 (Zhuyin)"
logger.dbg("zhuyin plugin: keyboard layout registered from", root)

-- PluginLoader instantiates every enabled plugin, so a plugin module must be a widget class.
local Zhuyin = WidgetContainer:extend{
    name = "zhuyin",
    is_doc_only = false,
}

function Zhuyin:init() end

return Zhuyin
