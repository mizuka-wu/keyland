#!/usr/bin/env bash
# S2: headless first-run — no browser, no SRP. bootstrap -> instance admin
# machine identity token -> create project. Endpoint + body shape verified from
# docs/self-hosting/guides/automated-bootstrapping (POST /api/v1/admin/bootstrap,
# POST /api/v1/projects).
set -euo pipefail
cd "$(dirname "$0")"
HOST_PORT=${HOST_PORT:-18080}
BASE=http://127.0.0.1:$HOST_PORT
source secrets.env

# zod 的 email 校验要求带点的域名，admin@localhost 会被 422 拒
EMAIL=${EMAIL:-admin@infshell.local}
PASSWORD=${PASSWORD:-$(openssl rand -base64 18)}

echo "==> POST $BASE/api/v1/admin/bootstrap"
resp=$(curl -fsS -X POST -H 'Content-Type: application/json' \
  -d "{\"email\":\"$EMAIL\",\"password\":\"$PASSWORD\",\"organization\":\"local\",\"setupToken\":\"$INSTANCE_SETUP_TOKEN\"}" \
  "$BASE/api/v1/admin/bootstrap")
TOKEN=$(printf '%s' "$resp" | jq -r '.identity.credentials.token')
[[ -n "$TOKEN" && "$TOKEN" != null ]] || { echo "no token in response:"; printf '%s\n' "$resp" | jq .; exit 1; }
umask 077; printf 'ADMIN_TOKEN=%s\nADMIN_EMAIL=%s\nADMIN_PASSWORD=%s\n' "$TOKEN" "$EMAIL" "$PASSWORD" > admin.env
echo "token saved to ./admin.env (len=${#TOKEN})"

echo "==> POST $BASE/api/v1/projects"
curl -fsS -X POST -H "Authorization: Bearer $TOKEN" -H 'Content-Type: application/json' \
  -d '{"projectName":"desktop-spike","projectDescription":"spike","slug":"desktop-spike","template":"default","type":"secret-manager"}' \
  "$BASE/api/v1/projects" | jq '{id: .project.id, slug: .project.slug, environment: (.environment | if type=="array" then map(.name) else . end)}'

echo "==> GET $BASE/api/v1/organization (auth sanity)"
curl -fsS -H "Authorization: Bearer $TOKEN" "$BASE/api/v1/organization" | jq '.organizations | length'
