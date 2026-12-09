#!/usr/bin/env bash
# R1 spike: minimal Infisical stack under an existing Docker engine (OrbStack here).
# Pin tags; volatile cache; API published on loopback only. Secrets in ./secrets.env (gitignored).
set -euo pipefail
cd "$(dirname "$0")"

INFISICAL_TAG=${INFISICAL_TAG:-v0.167.23}
PG_TAG=${PG_TAG:-16-alpine}
VALKEY_TAG=${VALKEY_TAG:-9-alpine}
HOST_PORT=${HOST_PORT:-18080}
NET=infshell
DATA=$PWD/data

if [[ ! -s secrets.env ]]; then
  umask 077
  {
    echo "ENCRYPTION_KEY=$(openssl rand -base64 32)"
    echo "AUTH_SECRET=$(openssl rand -hex 32)"
    echo "PG_PASSWORD=$(openssl rand -hex 16)"
    echo "INSTANCE_SETUP_TOKEN=$(openssl rand -hex 8)"
  } > secrets.env
  echo "generated ./secrets.env"
fi
# shellcheck disable=SC1091
source secrets.env

mkdir -p "$DATA/pg"
docker network create "$NET" 2>/dev/null || true

echo "==> valkey (volatile cache/queue)"
docker rm -f infshell-valkey 2>/dev/null || true
docker run -d --name infshell-valkey --network "$NET" \
  --restart unless-stopped \
  valkey/valkey:$VALKEY_TAG valkey-server --save "" --appendonly no --maxmemory-policy noeviction

echo "==> postgres"
docker rm -f infshell-pg 2>/dev/null || true
docker run -d --name infshell-pg --network "$NET" \
  --restart unless-stopped \
  -e POSTGRES_USER=infisical -e POSTGRES_PASSWORD="$PG_PASSWORD" -e POSTGRES_DB=infisical \
  -v "$DATA/pg:/var/lib/postgresql/data" \
  postgres:$PG_TAG

echo "==> waiting for pg"
for _ in $(seq 1 60); do
  if docker exec infshell-pg pg_isready -U infisical -q; then break; fi
  sleep 1
done

echo "==> infisical $INFISICAL_TAG"
docker rm -f infshell-api 2>/dev/null || true
docker run -d --name infshell-api --network "$NET" \
  --restart unless-stopped \
  -p 127.0.0.1:$HOST_PORT:8080 \
  -e ENCRYPTION_KEY="$ENCRYPTION_KEY" \
  -e AUTH_SECRET="$AUTH_SECRET" \
  -e DB_CONNECTION_URI="postgres://infisical:$PG_PASSWORD@infshell-pg:5432/infisical?sslmode=disable" \
  -e REDIS_URL="redis://infshell-valkey:6379" \
  -e SITE_URL="http://127.0.0.1:$HOST_PORT" \
  -e INSTANCE_SETUP_TOKEN="$INSTANCE_SETUP_TOKEN" \
  -e TELEMETRY_ENABLED=false \
  -e LOG_LEVEL=info \
  infisical/infisical:$INFISICAL_TAG

echo "==> waiting for /api/status"
for _ in $(seq 1 120); do
  if curl -fsS "http://127.0.0.1:$HOST_PORT/api/status" 2>/dev/null | grep -q Ok; then
    echo "ready"; break
  fi
  sleep 2
done
curl -fsS "http://127.0.0.1:$HOST_PORT/api/status"; echo
echo "==> listener check (must be 127.0.0.1)"
lsof -nP -iTCP:$HOST_PORT -sTCP:LISTEN | head -3
echo "==> memory footprint"
docker stats --no-stream --format '{{.Name}} {{.MemUsage}} {{.CPUPerc}}'
