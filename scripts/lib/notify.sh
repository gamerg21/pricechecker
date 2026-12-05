# shellcheck shell=bash
# Shared alert helpers for scripts/health-alert.sh and scripts/auto-update.sh.
# Source it; it defines functions only and changes no settings.
#
# Uses these variables from the caller's environment:
#   ALERT_WEBHOOK_URL     where to POST; when empty nothing is sent
#   ALERT_WEBHOOK_FORMAT  json (default): body {"text": "..."} for Slack-compatible
#                         webhooks; text: plain-text body for ntfy-style endpoints
#   ALERT_AUTH_TOKEN      optional; sent as "Authorization: Bearer <token>". Never logged.
# and a log() function defined by the caller.
#
# The webhook URL and token are passed to curl as a config on stdin, so neither
# appears in the process list. Values containing a newline or CR are refused.

# Refuse a URL or token containing a newline or CR: they go into a curl config file
# (on stdin), where a newline would start a new option. Never logs the values.
# Returns 1 (after logging) when a value is invalid.
notify_check_config() {
  local var
  for var in ALERT_WEBHOOK_URL ALERT_AUTH_TOKEN; do
    if [[ "${!var:-}" == *$'\n'* || "${!var:-}" == *$'\r'* ]]; then
      log "ERROR: ${var} contains a newline or carriage return; fix it in the environment"
      return 1
    fi
  done
  return 0
}

# Escape for a double-quoted curl config value: backslashes and quotes.
# (sed rather than ${var//}, whose backslash handling differs between bash versions.)
curl_config_quote() {
  printf '"%s"' "$(printf '%s' "$1" | sed 's/[\\"]/\\&/g')"
}

# notify_send MESSAGE [TITLE] [TAGS] [PRIORITY]
# POSTs MESSAGE to ALERT_WEBHOOK_URL. TITLE, TAGS and PRIORITY become ntfy headers
# in text format (other plain-text endpoints ignore them; json format leaves them out).
# Returns 0 when delivered (curl succeeded and the answer is a 2xx), 2 when no webhook
# is configured, 1 when the POST failed. Sets NOTIFY_POST_CODE (HTTP code) and
# NOTIFY_POST_RC (curl exit status) for the caller's log line. Logs nothing itself.
notify_send() {
  local message="$1" title="${2:-}" tags="${3:-}" priority="${4:-}"
  NOTIFY_POST_CODE=""
  NOTIFY_POST_RC=0
  [[ -n "${ALERT_WEBHOOK_URL:-}" ]] || return 2

  local content_type payload escaped curl_config
  local -a headers=()
  if [[ "${ALERT_WEBHOOK_FORMAT:-json}" == "text" ]]; then
    content_type="text/plain; charset=utf-8"
    payload="$message"
    # ntfy reads these headers; other plain-text endpoints ignore them.
    [[ -n "$title" ]] && headers+=(-H "Title: ${title}")
    [[ -n "$tags" ]] && headers+=(-H "Tags: ${tags}")
    [[ -n "$priority" ]] && headers+=(-H "Priority: ${priority}")
  else
    content_type="application/json"
    # JSON-escape: backslashes, quotes, and drop control characters.
    escaped="$(printf '%s' "$message" | tr -d '\000-\037' | sed 's/\\/\\\\/g; s/"/\\"/g')"
    payload="{\"text\":\"${escaped}\"}"
  fi

  # URL and token go in a curl config on stdin so neither appears in the process list.
  curl_config="url = $(curl_config_quote "$ALERT_WEBHOOK_URL")"
  if [[ -n "${ALERT_AUTH_TOKEN:-}" ]]; then
    curl_config+=$'\n'"header = $(curl_config_quote "Authorization: Bearer ${ALERT_AUTH_TOKEN}")"
  fi

  # Only a 2xx counts as delivered: a 3xx (redirect not followed) or any error fails.
  # Delivered only when curl itself succeeded (no transfer error such as a truncated
  # response) AND the answer is a 2xx.
  NOTIFY_POST_CODE="$(printf '%s\n' "$curl_config" | curl -sS --max-time 15 -K - -X POST \
    -H "Content-Type: ${content_type}" ${headers[@]+"${headers[@]}"} \
    --data-binary "$payload" -o /dev/null -w '%{http_code}')" || NOTIFY_POST_RC=$?
  [[ "$NOTIFY_POST_RC" -eq 0 && "$NOTIFY_POST_CODE" =~ ^2[0-9][0-9]$ ]]
}
