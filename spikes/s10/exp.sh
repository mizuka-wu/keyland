#!/usr/bin/env bash
# S10 helper：一次"删字段/改状态"实验 —— 下规则 → 跑 CLI → 收规则 → 摘要该次交互。
# 用法: ./exp.sh <标记名> '<JSON 规则数组>' [CLI 参数...]
set -uo pipefail
here=$(cd "$(dirname "$0")" && pwd)
mark=$1; rules=$2; shift 2
"$here/mangle.sh" "$rules" >/dev/null
out=$("$here/cli.sh" "$mark" "$@")
"$here/mangle.sh" '[]' >/dev/null
echo "$out" | sed -n '1,6p'
echo "-- 改写命中情况（按标记 $mark 找最近的抓包）："
f=$(ls -t "$here/captured" | grep -F -- "-$mark-" | head -1)
[[ -n $f ]] && jq -c --arg f "$f" '{file:$f,seq,status:.response.status,dropped:.mangle.dropped,missed:.mangle.drop_missed,bytes:.response.bytes}' \
  "$here/captured/$f"
