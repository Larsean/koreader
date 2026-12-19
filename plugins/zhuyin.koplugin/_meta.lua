local _ = require("gettext")
return {
    fullname = _("Zhuyin keyboard"),
    description = _([[Adds a Zhuyin (Bopomofo) on-screen keyboard with touch candidate selection, designed to keep e-ink refreshes to a minimum.

Enable it under Settings → Keyboard → Keyboard layouts. The dictionary file (zhuyin-lite.zyb) must be placed in the zhuyin folder of the KOReader data directory; see the plugin's README.]]),
}
