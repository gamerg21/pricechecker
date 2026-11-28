#!/usr/bin/env bash
# Poll the local /api/health endpoint and post a message to a webhook when the
# status changes (ok -> degraded, -> down, and recovery back to ok).
# Meant to run every 5 minutes from deploy/price-checker-health-alert.timer.
#
# Environment:
#   HEALTH_URL            default http://127.0.0.1:3100/api/health
#   ALERT_WEBHOOK_URL     where to POST alerts; when unset, transitions are only logged
#   ALERT_WEBHOOK_FORMAT  json (default): body {"text": "..."} for Slack-compatible
#                         webhooks (Slack, Mattermost, Rocket.Chat, Discord's /slack
#                         endpoint, Teams incoming webhooks).
#                         text: plain-text body, for ntfy-style endpoints
#                         (e.g. https://ntfy.example/your-topic).
#   ALERT_AUTH_TOKEN      optional; sent as "Authorization: Bearer <token>" (e.g. an
#                         ntfy access token for a protected topic). Never logged.
#   ALERT_NAME            label in the message (default: price-checker@<hostname>)
#   ALERT_STATE_FILE      last known status (default: $STATE_DIRECTORY/health-status,
#                         else /tmp/price-checker-health-status)
#
# Exit status: 0 normally (including when the app is down: that's what alerts are
# for); 1 when the webhook POST fails. The state file is only updated after a
# successful POST, so a failed alert is retried on the next run.
set -euo pipefail

HEALTH_URL="${HEALTH_URL:-http://127.0.0.1:3100/api/health}"
ALERT_WEBHOOK_URL="${ALERT_WEBHOOK_URL:-}"
ALERT_WEBHOOK_FORMAT="${ALERT_WEBHOOK_FORMAT:-json}"
ALERT_AUTH_TOKEN="${ALERT_AUTH_TOKEN:-}"
ALERT_NAME="${ALERT_NAME:-price-checker@$(hostname -s 2>/dev/null || hostname)}"
if [[ -n "${ALERT_STATE_FILE:-}" ]]; then
  STATE_FILE="$ALERT_STATE_FILE"
elif [[ -n "${STATE_DIRECTORY:-}" ]]; then
  # Set by systemd from StateDirectory= (the example unit uses one).
  STATE_FILE="${STATE_DIRECTORY%%:*}/health-status"
else
  STATE_FILE="/tmp/price-checker-health-status"
fi

log() { echo "health-alert: $*"; }

# --- Probe ----------------------------------------------------------------------
body=""
http_code="000"
if out="$(curl -sS --max-time 15 -w '\n%{http_code}' "$HEALTH_URL" 2>&1)"; then
  http_code="${out##*$'\n'}"
  body="${out%$'\n'*}"
fi

status="$(printf '%s' "$body" | sed -n 's/.*"status":"\([a-z]*\)".*/\1/p' | head -n 1)"
reasons="$(printf '%s' "$body" | sed -n 's/.*"reasons":\[\([^]]*\)\].*/\1/p' | head -n 1 | sed 's/","/; /g; s/^"//; s/"$//')"

case "$status" in
  ok | degraded | down) ;;
  *)
    status="down"
    if [[ "$http_code" == "000" ]]; then
      reasons="health endpoint unreachable (${HEALTH_URL})"
    else
      reasons="health endpoint returned HTTP ${http_code} without a status"
    fi
    ;;
esac

previous="unknown"
[[ -f "$STATE_FILE" ]] && previous="$(head -n 1 "$STATE_FILE" | tr -cd 'a-z')"
[[ -n "$previous" ]] || previous="unknown"

log "status=${status} previous=${previous} http=${http_code}${reasons:+ reasons=\"${reasons}\"}"

if [[ "$status" == "$previous" ]]; then
  exit 0
fi

# First run with a healthy app: remember it, nothing to announce.
if [[ "$previous" == "unknown" && "$status" == "ok" ]]; then
  echo "$status" >"$STATE_FILE"
  exit 0
fi

case "$status" in
  ok) message="[${ALERT_NAME}] RECOVERED: health is ok again (was ${previous})." ;;
  degraded) message="[${ALERT_NAME}] DEGRADED (was ${previous}): ${reasons:-no details}" ;;
  down) message="[${ALERT_NAME}] DOWN (was ${previous}): ${reasons:-no details}" ;;
esac

if [[ -z "$ALERT_WEBHOOK_URL" ]]; then
  log "ALERT_WEBHOOK_URL not set; not sending: ${message}"
  echo "$status" >"$STATE_FILE"
  exit 0
fi

headers=()
if [[ "$ALERT_WEBHOOK_FORMAT" == "text" ]]; then
  content_type="text/plain; charset=utf-8"
  payload="$message"
  # ntfy reads these headers; other plain-text endpoints ignore them.
  case "$status" in
    ok) headers+=(-H "Title: Price checker recovered" -H "Tags: white_check_mark" -H "Priority: default") ;;
    degraded) headers+=(-H "Title: Price checker degraded" -H "Tags: warning" -H "Priority: high") ;;
    down) headers+=(-H "Title: Price checker DOWN" -H "Tags: rotating_light" -H "Priority: urgent") ;;
  esac
else
  content_type="application/json"
  # JSON-escape: backslashes, quotes, and drop control characters.
  escaped="$(printf '%s' "$message" | tr -d '\000-\037' | sed 's/\\/\\\\/g; s/"/\\"/g')"
  payload="{\"text\":\"${escaped}\"}"
fi

if [[ -n "$ALERT_AUTH_TOKEN" ]]; then
  # Passed via a curl config on stdin so the token never appears in the process list.
  auth_config="header = \"Authorization: Bearer ${ALERT_AUTH_TOKEN}\""
else
  auth_config=""
fi

if printf '%s\n' "$auth_config" | curl -sS --fail --max-time 15 -K - -X POST \
  -H "Content-Type: ${content_type}" ${headers[@]+"${headers[@]}"} \
  --data-binary "$payload" "$ALERT_WEBHOOK_URL" >/dev/null; then
  log "alert sent: ${message}"
  echo "$status" >"$STATE_FILE"
else
  log "ERROR: webhook POST failed; will retry on the next run"
  exit 1
fi
