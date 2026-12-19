# Zhuyin keyboard

A Zhuyin (Bopomofo) on-screen keyboard for KOReader, with touch candidate selection and sentence-level
conversion. It is designed for e-ink screens: typing never redraws the text box, and only the cells of
the candidate row that actually changed are refreshed.

## Features

- Standard Dachen layout; punctuation and digits by swiping up on a key (or the symbol layer).
- Type a whole phrase first, then confirm word by word from left to right, as on a desktop IME.
  - The typed Zhuyin is shown as one string in the left cell of the candidate row.
  - Convert with Space, the *Convert* button, or automatically after a short pause (0.5–1.0 s, configurable or off).
  - Tap a candidate to confirm it and move on; Space or → accepts the current word, ← or Backspace goes back.
  - Typing more while converting extends the sentence; nothing is committed until you finish or press Enter.
- A syllable typed without a tone mark is treated as first tone.
- Word and bigram frequencies are read on demand from a single dictionary file; nothing large is kept in memory.
- Options (Settings → Keyboard → Keyboard layouts → Zhuyin): auto-convert delay, echo typed Zhuyin in the text box,
  highlight typing keys, show decode time, decode-speed benchmark.

## Installation

1. Copy this folder to `plugins/zhuyin.koplugin` (or into a folder listed in `extra_plugin_paths`).
2. Download the dictionary file `zhuyin-lite.zyb` from the
   [releases page](https://github.com/Larsean/koreader/releases/tag/zhuyin-dict-1) and put it in
   `<KOReader data directory>/zhuyin/` (on Kobo: `.adds/koreader/zhuyin/`). The SHA-256 of the file is
   `94e611a8302ff6a8faa7824097cac903f81882c52239b4d3b0762e773c625d2b`. A different location can be set
   with the `artifact` field of the `keyboard_chinese_zhuyin_settings` setting.
3. Restart KOReader and enable *Zhuyin* under Settings → Keyboard → Keyboard layouts.

Without the dictionary the keyboard still loads, and shows a message when conversion is attempted.

## Dictionary format

`zhuyin-lite.zyb` is a read-only binary file (header, syllable and word tables, unigram entries and bigram
pairs, all indexed for lookup by binary search). `zyb.lua` reads it with `io.seek`/`io.read` and runs a beam
search (width 32) over the syllable lattice, scoring each word with an interpolated unigram/bigram model.
The file is produced by a separate pipeline that is not part of this repository. The word list and readings
come from the libchewing dictionary; the frequencies were recounted from public Traditional Chinese text.
The file is distributed under the license of its sources (LGPL-2.1 for the word list, with attribution notices
for the corpora); see [DICTIONARY-LICENSE.md](DICTIONARY-LICENSE.md).

## Tests

The tests run under LuaJIT with stubbed KOReader modules; run them from the KOReader source root:

    plugins/zhuyin.koplugin/test/run_tests.sh <zhuyin-lite.zyb> <lua_cases_lite.tsv>

`lua_cases_lite.tsv` holds reference decodes produced by the Python implementation of the decoder, and the
decoder tests check that the Lua port gives identical results. Without those two files only the plugin
registration test runs.
