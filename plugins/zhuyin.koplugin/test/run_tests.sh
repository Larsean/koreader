#!/usr/bin/env bash
# 一次跑完全部測試。在 KOReader 原始碼根目錄執行:
#   plugins/zhuyin.koplugin/test/run_tests.sh <zhuyin-lite.zyb> <lua_cases_lite.tsv>
# 需要 luajit。lua_cases_lite.tsv(解碼器與 Python 參考實作的逐句比對資料)與 zhuyin-lite.zyb
# 由產生詞典的 Python 專案輸出(見 README.md);沒給的話只跑不需要它們的測試。
set -euo pipefail
cd "$(dirname "$0")/../../.."   # KOReader 原始碼根目錄(鍵盤測試要讀 frontend/ 內建的英文鍵盤)
T=plugins/zhuyin.koplugin/test
ZYB="${1:-}"
CASES="${2:-}"
echo "== 外掛註冊 =="
luajit "$T/test_plugin.lua"
if [ -z "$ZYB" ] || [ -z "$CASES" ] || [ ! -f "$ZYB" ] || [ ! -f "$CASES" ]; then
    echo "(沒有詞典或比對資料,略過其餘測試。用法見檔案開頭)"
    exit 0
fi
echo "== 解碼器與 Python 一致性 =="; luajit "$T/test_zyb.lua" "$ZYB" "$CASES"
echo "== 輸入法狀態機(輸入框回顯 開) =="; luajit "$T/test_ime.lua" "$ZYB" "$CASES" 300 inline
echo "== 輸入法狀態機(輸入框回顯 關,預設) =="; luajit "$T/test_ime.lua" "$ZYB" "$CASES" 300 noinline
echo "== 鍵盤配置與轉接層 =="; luajit "$T/test_layout.lua" "$ZYB" "$T/dachen.tsv" .
