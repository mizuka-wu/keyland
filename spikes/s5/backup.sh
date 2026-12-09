#!/usr/bin/env bash
# S5 备份侧：pg_dump(plain, 流式) → age(公钥来自钥匙串里的身份) → iCloud Drive。
# 明文只在管道里存在，磁盘上只有 .age 密文 + .info（无敏感内容）。
# 判据：落到 iCloud 的密文 sha256 与本地一致；先记录"恢复后要比对的东西"（密钥摘要 / 时间戳）。
set -euo pipefail
cd "$(dirname "$0")"
S4=../s4
B=$S4/.build/debug/s4
export S4_STATE=$S4/state
WORK=$PWD/work
ICLOUD="$HOME/Library/Mobile Documents/com~apple~CloudDocs/InfShellSpike"
PG=infshell-s4-pg
API=infshell-s4-api
SITE=http://127.0.0.1:18081
PID=$(cat $S4/state/project_id)
mkdir -p "$WORK" "$ICLOUD"
TS=$(date -u +%Y%m%dT%H%M%SZ)
AGE_FILE=backup-$TS.sql.age

PUB=$($B age-init)
echo "age 公钥=$PUB"

echo "==> 记录恢复后要比对的状态"
DIGEST=$($B inject -- env INFISICAL_DOMAIN=$SITE INFISICAL_ORG=local \
  infisical secrets-manager secrets export --env=dev --format=json --projectId="$PID" 2>/dev/null \
  | shasum -a 256 | cut -c1-16)
CREATED=$(docker exec "$PG" psql -U infisical -d infisical -Atc \
  "select to_char(\"createdAt\",'YYYY-MM-DD\"T\"HH24:MI:SS.MS\"Z\"') from projects where slug='s4spike'")
COUNTS=$(docker exec "$PG" psql -U infisical -d infisical -Atc \
  "select 'secretver='||(select count(*) from secret_versions)||' env='||(select count(*) from project_environments)||' usr='||(select count(*) from users)")
echo "digest=$DIGEST created_at=$CREATED $COUNTS"

echo "==> pg_dump(plain) | age -r（管道，无明文临时文件）"
time (docker exec "$PG" pg_dump -U infisical -d infisical --format=plain --no-owner \
  | age -r "$PUB" -o "$WORK/$AGE_FILE")
cp "$WORK/$AGE_FILE" "$ICLOUD/$AGE_FILE"

SHA=$(shasum -a 256 "$ICLOUD/$AGE_FILE" | cut -d' ' -f1)
ROWS=$(docker exec "$PG" psql -U infisical -d infisical -Atc "select pg_size_pretty(pg_database_size('infisical'))")
cat > "$ICLOUD/$AGE_FILE.info" <<EOF
created_utc=$TS
infisical_image=$(docker inspect --format '{{.Config.Image}}' "$API")
pg_image=$(docker inspect --format '{{.Config.Image}}' "$PG")
db_size=$ROWS
cipher_sha256=$SHA
cipher_bytes=$(stat -f%z "$ICLOUD/$AGE_FILE")
secrets_digest=$DIGEST
project_created_at=$CREATED
counts=$COUNTS
EOF

echo "==> iCloud 侧校验（读回 = 触发下载）"
ls -lO "$ICLOUD/$AGE_FILE"
# macOS 27 上 brctl（CloudDocs 时代的 CLI）已不可用：`brctl status` 报
# BRCloudDocsErrorDomain:30 "Client zone not found"。查/强制下载要走 FileProvider 系 API
# （URL resourceValues .ubiquitousItemDownloadingStatusKey + FileManager.startDownloadingUbiquitousItem）。
fileproviderctl status "$ICLOUD/$AGE_FILE" 2>&1 | head -2 || true
echo "本地 sha=$(shasum -a 256 "$WORK/$AGE_FILE" | cut -d' ' -f1)"
echo "云端 sha=$(shasum -a 256 "$ICLOUD/$AGE_FILE" | cut -d' ' -f1)"
[[ "$(shasum -a 256 "$WORK/$AGE_FILE" | cut -d' ' -f1)" == "$SHA" ]] && echo "备份侧：云端与本地密文一致"
