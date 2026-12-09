#!/usr/bin/env bash
# S5 恢复侧：从 iCloud Drive 取 .age → 用钥匙串里的 age 私钥解密（私钥只经 fifo）
# → 直接灌进全新初始化的 PG（先删数据目录）→ 起服务端 → 比对备份前记录的密钥摘要与时间戳。
# 用法：./restore.sh [云端 .age 路径]   缺省取最新一份
set -euo pipefail
cd "$(dirname "$0")"
S4=../s4
B=$S4/.build/debug/s4
export S4_STATE=$S4/state S4_SITE_URL=http://127.0.0.1:18081
WORK=$PWD/work
ICLOUD="$HOME/Library/Mobile Documents/com~apple~CloudDocs/InfShellSpike"
NET=infshell-s4
DATA=$S4/data
SITE=http://127.0.0.1:18081
mkdir -p "$WORK"

SRC=${1:-$(ls -1t "$ICLOUD"/*.sql.age | head -1)}
INFO="$SRC.info"
[[ -f $SRC && -f $INFO ]] || { echo "找不到 $SRC 或 $INFO" >&2; exit 2; }
echo "==> 源=$SRC"
grep -E 'cipher_sha256|secrets_digest|project_created_at|counts|db_size' "$INFO"

echo "==> 步骤1 云端可读性 / dataless 处理"
ls -lO "$SRC"
if ls -lO "$SRC" | grep -q dataless; then echo "状态：dataless（未本地化）"; else echo "状态：已在本地（无 dataless 标志）"; fi
# brctl 在 macOS 27 已失效（Client zone not found）；这里只做存在性/可读性判断，
# 真实现里用 FileManager.startDownloadingUbiquitousItem + ubiquitousItemDownloadingStatusKey。
fileproviderctl status "$SRC" 2>&1 | head -2 || true
ls -lO "$SRC" | grep -q dataless && { echo "仍然 dataless → 中止"; exit 1; }
echo "云端 sha=$(shasum -a 256 "$SRC" | cut -d' ' -f1)"
shasum -a 256 -c <(echo "$(grep '^cipher_sha256=' "$INFO" | cut -d= -f2)  $SRC")

echo "==> 步骤2 假装数据全丢：删数据目录 + 删容器"
docker rm -f infshell-s4-api infshell-s4-pg >/dev/null 2>&1 || true
rm -rf "$DATA/pg"

echo "==> 步骤3 用同一把钥匙串 KEK 起空集群"
mkdir -p "$DATA/pg"
$B envstream pg | docker run -d --name infshell-s4-pg --network "$NET" \
  --env-file /dev/stdin -v "$DATA/pg:/var/lib/postgresql/data" postgres:16-alpine >/dev/null
for _ in $(seq 1 60); do docker exec infshell-s4-pg pg_isready -U infisical -q >/dev/null 2>&1 && break; sleep 1; done

echo "==> 步骤4 age 私钥走 fifo（不落盘），解密流直接进 psql"
FIFO=$WORK/age-id.fifo
rm -f "$FIFO"; mkfifo "$FIFO"
chmod 600 "$FIFO"
( $B age-priv > "$FIFO" ) &
FPID=$!
time (age --decrypt -i "$FIFO" "$SRC" | docker exec -i infshell-s4-pg psql -U infisical -d infisical -q -v ON_ERROR_STOP=1 -f -)
wait $FPID 2>/dev/null || true
rm -f "$FIFO"

echo "==> 步骤5 起服务端并比对"
$B envstream api | docker run -d --name infshell-s4-api --network "$NET" \
  --env-file /dev/stdin -p 127.0.0.1:18081:8080 \
  infisical/infisical:$(cat $S4/state/infisical_tag 2>/dev/null || echo v0.167.23) >/dev/null
for _ in $(seq 1 120); do curl -fsS "$SITE/api/status" 2>/dev/null | grep -q '"message":"Ok"' && break; sleep 2; done
curl -fsS "$SITE/api/status" | head -c 120; echo

PID=$(cat $S4/state/project_id)
DIGEST=$($B inject -- env INFISICAL_DOMAIN=$SITE INFISICAL_ORG=local \
  infisical secrets-manager secrets export --env=dev --format=json --projectId="$PID" 2>/dev/null \
  | shasum -a 256 | cut -c1-16)
CREATED=$(docker exec infshell-s4-pg psql -U infisical -d infisical -Atc \
  "select to_char(\"createdAt\",'YYYY-MM-DD\"T\"HH24:MI:SS.MS\"Z\"') from projects where slug='s4spike'")
COUNTS=$(docker exec infshell-s4-pg psql -U infisical -d infisical -Atc \
  "select 'secretver='||(select count(*) from secret_versions)||' env='||(select count(*) from project_environments)||' usr='||(select count(*) from users)")
BEFORE_DIGEST=$(grep '^secrets_digest=' "$INFO" | cut -d= -f2)
BEFORE_CREATED=$(grep '^project_created_at=' "$INFO" | cut -d= -f2)
echo "secrets digest: before=$BEFORE_DIGEST after=$DIGEST"
echo "project created_at: before=$BEFORE_CREATED after=$CREATED"
echo "counts: $COUNTS"
[[ "$BEFORE_DIGEST" == "$DIGEST" && "$BEFORE_CREATED" == "$CREATED" ]] \
  && echo "S5 判定：通过（密钥与时间戳一致，未重新 bootstrap）" \
  || echo "S5 判定：失败"
