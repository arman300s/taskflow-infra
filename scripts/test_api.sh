#!/usr/bin/env bash
# Starts the TaskFlow API on a free local port with a temporary data file and calls every endpoint.
# Used by CI before a release; works the same on the laptop:  scripts/test_api.sh
set -euo pipefail
cd "$(dirname "$0")/.."

PORT=${TEST_PORT:-18000}
DATA=$(mktemp -d)
URL="http://127.0.0.1:$PORT"
VERSION=$(sed -n 's/^VERSION = "\(.*\)"/\1/p' app/taskflow_api.py)

APP_PORT=$PORT DATA_FILE="$DATA/tasks.json" python3 app/taskflow_api.py >"$DATA/api.log" 2>&1 &
PID=$!
trap 'kill $PID 2>/dev/null || true; rm -rf "$DATA"' EXIT

for _ in $(seq 1 50); do curl -fs "$URL/health" >/dev/null 2>&1 && break; sleep 0.1; done

fail=0
check() { # check <name> <expected http code> <curl args...>
  local name=$1 want=$2; shift 2
  local got
  got=$(curl -s -o "$DATA/body" -w '%{http_code}' "$@")
  if [[ $got == "$want" ]]; then
    echo "ok    $name ($got)"
  else
    echo "FAIL  $name: expected $want, got $got: $(cat "$DATA/body")"; fail=1
  fi
}
json() { python3 -c "import json,sys; d=json.load(open('$DATA/body')); print($1)"; }

check "GET /health" 200 "$URL/health"
[[ $(json 'd["status"], d["version"]') == "ok $VERSION" ]] || { echo "FAIL  /health body: $(cat "$DATA/body")"; fail=1; }

check "POST /tasks" 201 -X POST -d '{"title": "ci test"}' "$URL/tasks"
check "POST /tasks without title" 422 -X POST -d '{}' "$URL/tasks"
check "GET /tasks" 200 "$URL/tasks"
[[ $(json 'len(d), d[0]["title"]') == "1 ci test" ]] || { echo "FAIL  /tasks body: $(cat "$DATA/body")"; fail=1; }
check "GET /unknown" 404 "$URL/unknown"

if ((fail)); then
  echo "--- API log"; cat "$DATA/api.log"; exit 1
fi
echo "all API checks passed (v$VERSION)"
