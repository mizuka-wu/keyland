#!/usr/bin/env bash
# S4 端到端：整套服务端密钥只存在于「钥匙串 + 内存」，docker 侧只走 --env-file /dev/stdin。
# 用法：./flow.sh first     全新数据目录 → 起服务 → 无头 bootstrap → 写一条 secret → 记录摘要
#      ./flow.sh restart    只重建容器（保留数据卷）→ 起服务 → 读回 secret 并比对摘要
#                            （比对通过 = 不需要重新 bootstrap、不需要新 KEK）
set -euo pipefail
cd "$(dirname "$0")"
export S4_STATE=$PWD/state S4_SITE_URL=http://127.0.0.1:18081
B="timeout 25 .build/debug/s4"
swift build 2>&1 | grep -E "error:" && exit 1 || true
NET=infshell-s4
DATA=$PWD/data
HOST_PORT=18081
SITE=http://127.0.0.1:$HOST_PORT
INFISICAL_TAG=${INFISICAL_TAG:-v0.167.23}
mode=${1:-first}
mkdir -p state

up() {
  mkdir -p "$DATA/pg"
  docker network create "$NET" >/dev/null 2>&1 || true
  docker rm -f infshell-s4-api infshell-s4-pg infshell-s4-valkey 2>/dev/null || true
  docker run -d --name infshell-s4-valkey --network "$NET" \
    valkey/valkey:9-alpine valkey-server --save "" --appendonly no --maxmemory-policy noeviction >/dev/null
  $B envstream pg | docker run -d --name infshell-s4-pg --network "$NET" \
    --env-file /dev/stdin -v "$DATA/pg:/var/lib/postgresql/data" postgres:16-alpine >/dev/null
  for _ in $(seq 1 60); do
    docker exec infshell-s4-pg pg_isready -U infisical -q >/dev/null 2>&1 && break
    sleep 1
  done
  $B envstream api | docker run -d --name infshell-s4-api --network "$NET" \
    --env-file /dev/stdin -p 127.0.0.1:$HOST_PORT:8080 \
    infisical/infisical:$INFISICAL_TAG >/dev/null
  for _ in $(seq 1 120); do
    curl -fsS "$SITE/api/status" 2>/dev/null | grep -q '"message":"Ok"' && break
    sleep 2
  done
  curl -fsS "$SITE/api/status" | head -c 200; echo
}

authget() { # $1=url ；token 只走 stdin 里的 curl 配置，不进 argv
  $B inject -- sh -c 'printf "url = \"%s\"\nheader = \"Authorization: Bearer $INFISICAL_TOKEN\"\n" "$1" | curl -sS -K -' _ "$1"
}

digest_secrets() { # 让服务端解密导出全部 secret，取摘要（错 KEK 会得到不同摘要/报错）
  $B inject -- env INFISICAL_DOMAIN=$SITE INFISICAL_ORG=local \
    infisical secrets-manager secrets export --env=dev --format=json --projectId="$1" 2>/dev/null \
    | shasum -a 256 | cut -c1-16
}

case "$mode" in
first)
  rm -rf "$DATA" state/project_id state/digest_before
  $B vault-init | tee state_fp.txt
  up
  echo "==> bootstrap（密码与 token 只经 stdin/环境变量）"
  PW=$(openssl rand -base64 18)
  printf '%s' "$PW" | $B token-put ADMIN_PASSWORD
  $B inject -- sh -c 'printf "{\"email\":\"admin@infshell.local\",\"password\":\"%s\",\"organization\":\"local\",\"setupToken\":\"%s\"}" "$ADMIN_PASSWORD" "$INSTANCE_SETUP_TOKEN" \
      | curl -sS -X POST -H "Content-Type: application/json" --data-binary @- http://127.0.0.1:18081/api/v1/admin/bootstrap' \
    | jq -r '.identity.credentials.token' | $B token-put INFISICAL_TOKEN
  echo "==> 建项目"
  $B inject -- sh -c 'curl -sS -X POST -H "Authorization: Bearer $INFISICAL_TOKEN" -H "Content-Type: application/json" \
      -d "{\"projectName\":\"s4 spike\",\"projectDescription\":\"s4 spike\",\"slug\":\"s4spike\",\"template\":\"default\",\"type\":\"secret-manager\"}" \
      http://127.0.0.1:18081/api/v1/projects' | jq -r '.project.id' | tee state/project_id
  PID=$(cat state/project_id)
  echo "==> 写 secret + 摘要"
  $B inject -- env INFISICAL_DOMAIN=$SITE INFISICAL_ORG=local \
    infisical secrets-manager secrets create SPIKE_SECRET=s4-roundtrip-value --projectId="$PID" --env dev >/dev/null
  digest_secrets "$PID" | tee state/digest_before
  echo "==> 磁盘上有什么（应只有密文 blob 与非敏感 id/摘要）"
  ls -l state | awk 'NR>1{print $1, $5, $9}'
  strings state/blob.bin | grep -cE "ENCRYPTION_KEY|AUTH_SECRET|PG_PASSWORD" || true
  echo "==> 有没有 security 子进程 / 授权弹窗进程"
  echo "security 调用次数（本脚本内）=0；SecurityAgent 进程数=$(pgrep -x SecurityAgent | wc -l | tr -d ' ')"
  ;;
restart)
  up
  PID=$(cat state/project_id)
  echo "==> 未重新 bootstrap，直接用钥匙串里的 token 读回"
  authget "http://127.0.0.1:18081/api/v1/projects" | jq '.projects | length' | sed 's/^/projects=/'
  digest_secrets "$PID" | tee state/digest_after
  echo "before=$(cat state/digest_before) after=$(cat state/digest_after)"
  [[ "$(cat state/digest_before)" == "$(cat state/digest_after)" ]] && echo "S4 判定：一致 → 不需要重新 bootstrap" || echo "S4 判定：不一致 → 失败"
  ;;
*)
  echo "用法: $0 first|restart" >&2; exit 2
  ;;
esac
