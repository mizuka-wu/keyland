#!/usr/bin/env bash
# S10 helper：给记录代理下响应改写规则（做"删字段"破坏性实验）。
# 用法: ./mangle.sh '<JSON 规则数组>'   （规则格式见 proxy.py 文件头；传 '[]' 清除）
set -euo pipefail
rules=${1:-'[]'}
curl -sS -X POST -H 'Content-Type: application/json' --data "$rules" \
  http://127.0.0.1:18099/__proxy/mangle | python3 -c 'import sys,json; print(json.dumps(json.load(sys.stdin), ensure_ascii=False)[:400])'
