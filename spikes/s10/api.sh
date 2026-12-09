#!/usr/bin/env bash
# S10 helper：带 Bearer 打真实实例(18081)或代理(18099)。
# 令牌由 s4 工具从钥匙串注入到子进程 env，只在子进程里展开进 curl 配置（走 stdin），不进 argv、不落盘。
# 用法: ./api.sh METHOD URL [curl 其它参数...]  例：./api.sh POST URL --data-binary @body.json
set -euo pipefail
here=$(cd "$(dirname "$0")" && pwd)
[[ $# -ge 2 ]] || { echo "用法: $0 METHOD URL [curl 参数...]" >&2; exit 2; }
method=$1; url=$2; shift 2
S4_STATE="$here/../s4/state" exec "$here/../s4/.build/debug/s4" inject -- \
  sh -c 'p=$(printf "header = \"Authorization: Bearer $INFISICAL_TOKEN\"\nheader = \"Content-Type: application/json\"")
        printf "url = \"%s\"\n%s\n" "$1" "$p" | curl -sS -K - -X "$2" "${@:3}" -w "\nHTTP=%{http_code}\n"' \
  _ "$url" "$method" "$@"
