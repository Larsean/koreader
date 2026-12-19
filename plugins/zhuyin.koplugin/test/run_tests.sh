#!/usr/bin/env bash
# Runs all tests. Run it from the KOReader source root:
#   plugins/zhuyin.koplugin/test/run_tests.sh <zhuyin-lite.zyb> <lua_cases_lite.tsv>
# Needs luajit. lua_cases_lite.tsv (reference decodes of the Python implementation, compared sentence by
# sentence) and zhuyin-lite.zyb come from the Python project that builds the dictionary (see README.md);
# without them only the tests that do not need them run.
set -euo pipefail
cd "$(dirname "$0")/../../.."   # KOReader source root (the keyboard test reads the built-in English keyboard under frontend/)
T=plugins/zhuyin.koplugin/test
ZYB="${1:-}"
CASES="${2:-}"
echo "== plugin registration =="
luajit "$T/test_plugin.lua"
if [ -z "$ZYB" ] || [ -z "$CASES" ] || [ ! -f "$ZYB" ] || [ ! -f "$CASES" ]; then
    echo "(no dictionary or reference data: skipping the remaining tests; see the usage at the top)"
    exit 0
fi
echo "== decoder equals the Python reference =="; luajit "$T/test_zyb.lua" "$ZYB" "$CASES"
echo "== IME state machine (text box echo on) =="; luajit "$T/test_ime.lua" "$ZYB" "$CASES" 300 inline
echo "== IME state machine (text box echo off, default) =="; luajit "$T/test_ime.lua" "$ZYB" "$CASES" 300 noinline
echo "== keyboard layout and adapter =="; luajit "$T/test_layout.lua" "$ZYB" "$T/dachen.tsv" .
