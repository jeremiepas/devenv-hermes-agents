#!/usr/bin/env bash
# Mint a Cognee API key for Hermes on the self-hosted server.
# Logs in as the default user (DEFAULT_USER_EMAIL / DEFAULT_USER_PASSWORD from
# cognee/.env) and creates a key with POST /api/v1/auth/api-keys.
# Prints the key on stdout; put it in each Hermes profile's .env as COGNEE_API_KEY.
set -euo pipefail

readonly BASE_URL="${COGNEE_BASE_URL:-http://127.0.0.1:8020}"
readonly ENV_FILE="$(dirname "$0")/../.env"
readonly EMAIL="${DEFAULT_USER_EMAIL:-hermes@example.com}"

password="${DEFAULT_USER_PASSWORD:-}"
if [[ -z "${password}" && -f "${ENV_FILE}" ]]; then
  password="$(grep -E '^DEFAULT_USER_PASSWORD=' "${ENV_FILE}" | cut -d= -f2-)"
fi
if [[ -z "${password}" ]]; then
  echo "DEFAULT_USER_PASSWORD not set (env or cognee/.env)" >&2
  exit 1
fi

curl -fsS "${BASE_URL}/health" >/dev/null || {
  echo "Cognee server not answering on ${BASE_URL}/health" >&2
  exit 1
}

token="$(curl -fsS -X POST "${BASE_URL}/api/v1/auth/login" \
  --data-urlencode "username=${EMAIL}" \
  --data-urlencode "password=${password}" \
  | python3 -c 'import json,sys; print(json.load(sys.stdin)["access_token"])')"

curl -fsS -X POST "${BASE_URL}/api/v1/auth/api-keys" \
  -H "Authorization: Bearer ${token}" \
  -H 'Content-Type: application/json' \
  -d '{"name": "hermes"}' \
  | python3 -c 'import json,sys; d=json.load(sys.stdin); print(d.get("key") or d.get("api_key") or json.dumps(d))'
