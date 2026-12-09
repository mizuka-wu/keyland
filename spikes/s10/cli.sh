#!/usr/bin/env bash
# S10 helper：把官方 CLI 指到记录代理(18099)跑一条命令，并在代理里打分隔标记。
# 令牌由 s4 工具从钥匙串注入（env 传递）；CLI 的 HOME 隔离在 tmp/home，配置不污染真实 HOME。
# 用法: ./cli.sh <标记名> [CLI 参数...]        （CLI 默认带 --domain=代理 与 --silent）
#       RAW=1 ./cli.sh ...                    额外透传 stdin（交互式命令用）
set -uo pipefail
here=$(cd "$(dirname "$0")" && pwd)
[[ $# -ge 1 ]] || { echo "用法: $0 <标记名> [CLI 参数...]" >&2; exit 2; }
mark=$1; shift
slug=${mark//[^A-Za-z0-9._-]/_}
curl -s -o /dev/null "http://127.0.0.1:18099/__proxy/mark/$slug"
mkdir -p "$here/tmp/home" "$here/tmp/out"
log="$here/tmp/out/$slug.log"
cwd=${CLI_CWD:-$here}
cd "$cwd"
start=$(date +%s)
S4_STATE="$here/../s4/state" "$here/../s4/.build/debug/s4" inject -- \
  env HOME="$here/tmp/home" NO_COLOR=1 INFISICAL_DISABLE_TELEMETRY=1 DO_NOT_TRACK=1 \
      INFISICAL_DOMAIN=http://127.0.0.1:18099 \
  timeout ${CLI_TIMEOUT:-30} /opt/homebrew/bin/infisical --silent "$@" < /dev/null >"$log" 2>&1
rc=$?
echo "== rc=$rc  用时 $(( $(date +%s) - start ))s  日志: tmp/out/$slug.log"
sed -n '1,45p' "$log"
