#!/usr/bin/env bash
# tear down the R1 spike stack (data stays in ./data; rm -rf ./data to reset)
set -uo pipefail
cd "$(dirname "$0")"
docker rm -f infshell-api infshell-pg infshell-valkey 2>/dev/null
docker network rm infshell 2>/dev/null
echo "down. data left in ./data"
