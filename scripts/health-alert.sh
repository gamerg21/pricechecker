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
#                         else /tmp/price-checker-health-status). The count of
#                         consecutive unconfirmed non-ok checks is kept next to it
#                         in <state file>.pending.
#   ALERT_CONFIRM_RUNS    consecutive non-ok checks needed before alerting a change
#                         to degraded/down (default 2). Recovery alerts at once.
#
# The probe retries (3 times, 5 s apart, also on connection refused). Only an
# HTTP 200, or a 503 whose body says "down", is trusted; any other answer
# (5xx, no answer) counts as down whatever the body says.
#
#   MAINTENANCE_FLAG      file written by scripts/auto-update.sh (and the release-layout
#                         migration) while the app is deliberately stopped
#                         (default /run/price-checker/maintenance). While it is fresh,
#                         this script skips the check: no probe, no alert, state left
#                         unchanged. A flag older than MAINTENANCE_MAX_AGE_MIN
#                         (default 30) minutes is treated as stale and ignored.
#
# The webhook URL and token are passed to curl as a config on stdin, so neither
# appears in the process list. Values containing a newline or CR are refused.
# The sending code lives in scripts/lib/notify.sh (shared with auto-update.sh).
#
# Exit status: 0 normally (including when the app is down: that's what alerts are
# for); 1 when the webhook POST fails or the config is invalid. The state file is
# only updated after a successful POST, so a failed alert is retried on the next run.
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source-path=SCRIPTDIR source=lib/notify.sh
. "$SCRIPT_DIR/lib/notify.sh"

HEALTH_URL="${HEALTH_URL:-http://127.0.0.1:3100/api/health}"
ALERT_WEBHOOK_URL="${ALERT_WEBHOOK_URL:-}"
ALERT_WEBHOOK_FORMAT="${ALERT_WEBHOOK_FORMAT:-json}"
ALERT_AUTH_TOKEN="${ALERT_AUTH_TOKEN:-}"
ALERT_NAME="${ALERT_NAME:-price-checker@$(hostname -s 2>/dev/null || hostname)}"
ALERT_CONFIRM_RUNS="${ALERT_CONFIRM_RUNS:-2}"
MAINTENANCE_FLAG="${MAINTENANCE_FLAG:-/run/price-checker/maintenance}"
MAINTENANCE_MAX_AGE_MIN="${MAINTENANCE_MAX_AGE_MIN:-30}"
if [[ -n "${ALERT_STATE_FILE:-}" ]]; then
  STATE_FILE="$ALERT_STATE_FILE"
elif [[ -n "${STATE_DIRECTORY:-}" ]]; then
  # Set by systemd from StateDirectory= (the example unit uses one).
  STATE_FILE="${STATE_DIRECTORY%%:*}/health-status"
else
  STATE_FILE="/tmp/price-checker-health-status"
fi

PENDING_FILE="${STATE_FILE}.pending"

log() { echo "health-alert: $*"; }

[[ "$ALERT_CONFIRM_RUNS" =~ ^[1-9][0-9]*$ ]] || {
  log "ERROR: ALERT_CONFIRM_RUNS must be a positive integer (got '${ALERT_CONFIRM_RUNS}')"
  exit 1
}

[[ "$MAINTENANCE_MAX_AGE_MIN" =~ ^[1-9][0-9]*$ ]] || {
  log "ERROR: MAINTENANCE_MAX_AGE_MIN must be a positive integer (got '${MAINTENANCE_MAX_AGE_MIN}')"
  exit 1
}

# Values go into a curl config file (on stdin), where a newline would start a new
# option. Refuse them instead of trying to escape them. Never log the values.
notify_check_config || exit 1

# --- Maintenance (planned update or migration) -----------------------------------
# A fresh flag means the app is stopped on purpose: skip this run entirely and leave
# the state and pending files alone, so neither a "down" nor a "recovered" alert is
# sent for the planned restart. A stale flag (the updater died) is ignored.
if [[ -f "$MAINTENANCE_FLAG" ]]; then
  flag_mtime="$(stat -c %Y -- "$MAINTENANCE_FLAG" 2>/dev/null || echo 0)"
  flag_age=$(( $(date +%s) - flag_mtime ))
  if (( flag_age >= 0 && flag_age < MAINTENANCE_MAX_AGE_MIN * 60 )); then
    log "maintenance in progress ($(head -c 200 -- "$MAINTENANCE_FLAG" 2>/dev/null | tr -d '\000-\037' || true)); skipping this check"
    exit 0
  fi
  log "ignoring stale maintenance flag ${MAINTENANCE_FLAG} (${flag_age}s old)"
fi

# --- Probe ----------------------------------------------------------------------
body=""
http_code="000"
# --retry covers timeouts and 408/429/5xx answers; --retry-connrefused also covers
# the app restarting. The body goes to a file that curl truncates before each retry,
# so only the final answer is parsed (stdout would hold every attempt's body).
probe_file="$(mktemp)"
trap 'rm -f -- "$probe_file"' EXIT
if code="$(curl -sS --max-time 15 --retry 3 --retry-connrefused --retry-delay 5 \
  -o "$probe_file" -w '%{http_code}' "$HEALTH_URL" 2>/dev/null)"; then
  http_code="$code"
  body="$(cat -- "$probe_file")"
fi

if command -v jq >/dev/null 2>&1; then
  # Top-level fields only; tolerant of any JSON spacing.
  body_status="$(printf '%s' "$body" | jq -rs 'last | if type == "object" then (.status // empty) else empty end' 2>/dev/null | head -n 1 || true)"
  body_reasons="$(printf '%s' "$body" | jq -rs 'last | if type == "object" then ((.reasons // []) | map(tostring) | join("; ")) else empty end' 2>/dev/null || true)"
else
  # Fallback without jq: first "status" value (the endpoint emits it first), any spacing.
  body_status="$(printf '%s' "$body" | sed -n 's/^[^"]*"status"[[:space:]]*:[[:space:]]*"\([a-z]*\)".*/\1/p' | head -n 1)"
  body_reasons="$(printf '%s' "$body" | sed -n 's/.*"reasons"[[:space:]]*:[[:space:]]*\[\([^]]*\)\].*/\1/p' | head -n 1 | sed 's/"[[:space:]]*,[[:space:]]*"/; /g; s/^[[:space:]]*"//; s/"[[:space:]]*$//')"
fi

# Trust the body only for a 200 (ok/degraded) or a 503 that says down (the app's
# own "database unreadable" answer). Anything else, e.g. a proxy's 502 page or a
# 5xx carrying a stale "ok" body, means down.
status="down"
reasons=""
if [[ "$http_code" == "200" && "$body_status" =~ ^(ok|degraded|down)$ ]]; then
  status="$body_status"
  reasons="$body_reasons"
elif [[ "$http_code" == "503" && "$body_status" == "down" ]]; then
  reasons="$body_reasons"
elif [[ "$http_code" == "000" ]]; then
  reasons="health endpoint unreachable (${HEALTH_URL})"
elif [[ "$http_code" == "200" ]]; then
  reasons="health endpoint returned HTTP 200 without a status"
else
  reasons="health endpoint returned HTTP ${http_code}"
fi

previous="unknown"
# shellcheck disable=SC2018 # status words are plain ASCII
[[ -f "$STATE_FILE" ]] && previous="$(head -n 1 "$STATE_FILE" | tr -cd 'a-z')"
[[ -n "$previous" ]] || previous="unknown"

log "status=${status} previous=${previous} http=${http_code}${reasons:+ reasons=\"${reasons}\"}"

if [[ "$status" == "$previous" ]]; then
  # Back to the confirmed status: forget any unconfirmed blip.
  rm -f -- "$PENDING_FILE"
  exit 0
fi

# First run with a healthy app: remember it, nothing to announce.
if [[ "$previous" == "unknown" && "$status" == "ok" ]]; then
  echo "$status" >"$STATE_FILE"
  rm -f -- "$PENDING_FILE"
  exit 0
fi

# A change to degraded/down must be seen ALERT_CONFIRM_RUNS times in a row (any
# mix of degraded and down) before it is announced. Recovery is announced at once.
if [[ "$status" != "ok" ]]; then
  pending=0
  [[ -f "$PENDING_FILE" ]] && pending="$(head -n 1 "$PENDING_FILE" | tr -cd '0-9')"
  pending=$(( ${pending:-0} + 1 ))
  echo "$pending" >"$PENDING_FILE"
  if (( pending < ALERT_CONFIRM_RUNS )); then
    log "unconfirmed ${status} (${pending}/${ALERT_CONFIRM_RUNS}); not alerting yet"
    exit 0
  fi
fi

case "$status" in
  ok) message="[${ALERT_NAME}] RECOVERED: health is ok again (was ${previous})." ;;
  degraded) message="[${ALERT_NAME}] DEGRADED (was ${previous}): ${reasons:-no details}" ;;
  down) message="[${ALERT_NAME}] DOWN (was ${previous}): ${reasons:-no details}" ;;
esac

if [[ -z "$ALERT_WEBHOOK_URL" ]]; then
  log "ALERT_WEBHOOK_URL not set; not sending: ${message}"
  echo "$status" >"$STATE_FILE"
  rm -f -- "$PENDING_FILE"
  exit 0
fi

# ntfy title/tags/priority (used in text format only).
case "$status" in
  ok) title="Price checker recovered" tags="white_check_mark" priority="default" ;;
  degraded) title="Price checker degraded" tags="warning" priority="high" ;;
  down) title="Price checker DOWN" tags="rotating_light" priority="urgent" ;;
esac

# Only a 2xx counts as delivered: a 3xx (redirect not followed) or any error keeps the
# old state so the next run retries.
if notify_send "$message" "$title" "$tags" "$priority"; then
  log "alert sent: ${message}"
  echo "$status" >"$STATE_FILE"
  rm -f -- "$PENDING_FILE"
else
  log "ERROR: webhook POST failed (HTTP ${NOTIFY_POST_CODE:-none}, curl exit ${NOTIFY_POST_RC}); will retry on the next run"
  exit 1
fi
