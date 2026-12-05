#!/usr/bin/env bash
# Nightly self-updater for a release-directory install (see "Automatic updates" in
# docs/on-prem-deployment.md). Runs as root from deploy/price-checker-auto-update.timer.
#
#   /opt/pricechecker/                 root:root 755
#     repo.git/                        root-owned bare mirror of the GitHub repo (main + tags)
#     releases/<tag>/                  one checkout + node_modules + build per release
#     current -> releases/<tag>        the release the service runs
#     previous -> releases/<tag>       the release that ran before it (rollback target)
#     shared/.env                      settings (root:pricechecker 640)
#     shared/data/                     SQLite database (pricechecker)
#     shared/public/                   uploaded kiosk logo (pricechecker)
#     shared/pre-update/               database copies taken right before each update
#     shared/home/                     HOME for builds (npm cache)
#     shared/deploy.lock               flock shared with the backup unit
#     bin/                             root-owned copies of the ops scripts (this one too)
#
# One run:
#   1. read AUTO_UPDATE (on | notify | off; default off) and alert settings from shared/.env
#   2. take the deploy lock (flock), so runs, backups and manual deploys never overlap
#   3. fetch main and tags; pick the highest stable vX.Y.Z tag above the current release
#      (capped at AUTO_UPDATE_PIN when set; tags whose update was rolled back are skipped)
#      and check it is reachable from main. Nothing newer: exit quietly.
#   4. notify mode: send "vB available" once per tag and stop.
#   5. preflight: tools, free disk, current health
#   6. build releases/<tag>.tmp as the app user with SQLITE_PATH on a throwaway database;
#      rename to releases/<tag> only on success. A failed build leaves the live app alone.
#   7. pause alerts (maintenance flag), stop the app, copy the database with VACUUM INTO
#      (+ quick_check), switch `current` atomically, start the app (it migrates on start)
#   8. verify /api/health for up to VERIFY_TIMEOUT seconds (HTTP 200 and ok/degraded,
#      and the reported version matches the tag when the release reports one)
#   9. on failure: stop, switch back, move the failed version's database files aside,
#      restore the pre-update copy, start and verify. If that fails too: urgent alert.
#  10. prune old releases and database copies; install this release's ops scripts in bin/
#
# Usage: auto-update.sh [--dry-run] [--retry-failed]
#        auto-update.sh --rollback [--dry-run]
#   --dry-run       say what would happen; change nothing (fetches into a throwaway repo)
#   --retry-failed  also consider tags whose update was rolled back before
#   --rollback      switch the code back to the `previous` release now (no database
#                   restore; see the docs) and stop nightly runs from re-installing the
#                   abandoned tag. Works whatever AUTO_UPDATE is set to.
#
# Settings (environment wins over shared/.env; only these keys are read from the file,
# and the file is parsed, never executed):
#   AUTO_UPDATE           on | notify | off (default off)
#   AUTO_UPDATE_PIN       optional vX.Y.Z: never update past this tag
#   ALERT_WEBHOOK_URL, ALERT_WEBHOOK_FORMAT, ALERT_AUTH_TOKEN, ALERT_NAME
#                         same as scripts/health-alert.sh (scripts/lib/notify.sh)
#   HEALTH_URL            default http://127.0.0.1:3100/api/health
#   SQLITE_PATH           default $APP_BASE/shared/data/price-checker.db
# Paths and tuning (environment only): APP_BASE (/opt/pricechecker), APP_USER
# (pricechecker), SERVICE (price-checker), MAIN_BRANCH (main), STATE_DIR
# ($STATE_DIRECTORY or /var/lib/price-checker-update), MAINTENANCE_FLAG
# (/run/price-checker/maintenance), VERIFY_TIMEOUT (180), VERIFY_INTERVAL (5),
# LOCK_WAIT (1800), BUILD_TIMEOUT (2700), KEEP_RELEASES (3), KEEP_DB_BACKUPS (3),
# BUILD_PATH (system PATH for the build).
#
# Exit status: 0 nothing to do, notified, or updated; 1 an update or check failed (the
# live app was left on, or put back on, the old release); 2 the rollback failed too.
set -euo pipefail
umask 022

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source-path=SCRIPTDIR source=lib/notify.sh
. "$SCRIPT_DIR/lib/notify.sh"

log() {
  echo "auto-update: $*"
  if [[ -n "${RUN_LOG:-}" ]]; then printf '%s %s\n' "$(date '+%F %T')" "$*" >>"$RUN_LOG" 2>/dev/null || true; fi
}
die() {
  log "ERROR: $*"
  exit 1
}

DRY_RUN=0
RETRY_FAILED=0
DO_ROLLBACK=0
for arg in "$@"; do
  case "$arg" in
    --dry-run) DRY_RUN=1 ;;
    --retry-failed) RETRY_FAILED=1 ;;
    --rollback) DO_ROLLBACK=1 ;;
    -h | --help)
      sed -n '2,/^set -euo/p' "${BASH_SOURCE[0]}" | sed '$d; s/^# \{0,1\}//'
      exit 0
      ;;
    *) die "unknown argument: $arg (see --help)" ;;
  esac
done

# --- Paths --------------------------------------------------------------------------
APP_BASE="${APP_BASE:-/opt/pricechecker}"
APP_USER="${APP_USER:-pricechecker}"
SERVICE="${SERVICE:-price-checker}"
MAIN_BRANCH="${MAIN_BRANCH:-main}"
RELEASES="$APP_BASE/releases"
SHARED="$APP_BASE/shared"
CURRENT_LINK="$APP_BASE/current"
PREVIOUS_LINK="$APP_BASE/previous"
MIRROR="$APP_BASE/repo.git"
OPS_BIN="$APP_BASE/bin"
ENV_FILE="${ENV_FILE:-$SHARED/.env}"
LOCK_FILE="${LOCK_FILE:-$SHARED/deploy.lock}"
PRE_DIR="$SHARED/pre-update"
BUILD_HOME="$SHARED/home"
if [[ -n "${STATE_DIR:-}" ]]; then
  :
elif [[ -n "${STATE_DIRECTORY:-}" ]]; then
  STATE_DIR="${STATE_DIRECTORY%%:*}" # set by systemd from StateDirectory=
else
  STATE_DIR="/var/lib/price-checker-update"
fi
FAILED_TAGS_FILE="$STATE_DIR/failed-tags"
NOTIFIED_FILE="$STATE_DIR/notified-available"
MAINTENANCE_FLAG="${MAINTENANCE_FLAG:-/run/price-checker/maintenance}"
VERIFY_TIMEOUT="${VERIFY_TIMEOUT:-180}"
VERIFY_INTERVAL="${VERIFY_INTERVAL:-5}"
LOCK_WAIT="${LOCK_WAIT:-1800}"
BUILD_TIMEOUT="${BUILD_TIMEOUT:-2700}"
KEEP_RELEASES="${KEEP_RELEASES:-3}"
KEEP_DB_BACKUPS="${KEEP_DB_BACKUPS:-3}"
BUILD_PATH="${BUILD_PATH:-/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin}"
TAG_RE='^v(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)$'

for v in VERIFY_TIMEOUT VERIFY_INTERVAL LOCK_WAIT BUILD_TIMEOUT KEEP_RELEASES KEEP_DB_BACKUPS; do
  [[ "${!v}" =~ ^[1-9][0-9]*$ ]] || die "$v must be a positive integer (got '${!v}')"
done
((KEEP_RELEASES >= 2)) || die "KEEP_RELEASES must be at least 2 (current and previous)"

# --- Settings from shared/.env -------------------------------------------------------
SETTINGS_KEYS=(AUTO_UPDATE AUTO_UPDATE_PIN ALERT_WEBHOOK_URL ALERT_WEBHOOK_FORMAT
  ALERT_AUTH_TOKEN ALERT_NAME HEALTH_URL SQLITE_PATH)
declare -A FROM_ENV=()
for key in "${SETTINGS_KEYS[@]}"; do
  [[ -n "${!key+x}" ]] && FROM_ENV[$key]=1
done
# KEY=VALUE lines (optionally "export KEY=..."), surrounding quotes stripped. Only the
# keys above are taken; nothing is evaluated. Later lines win, like systemd.
if [[ -r "$ENV_FILE" ]]; then
  while IFS= read -r line || [[ -n "$line" ]]; do
    line="${line%$'\r'}"
    [[ "$line" =~ ^[[:space:]]*(export[[:space:]]+)?([A-Za-z_][A-Za-z0-9_]*)=(.*)$ ]] || continue
    key="${BASH_REMATCH[2]}"
    val="${BASH_REMATCH[3]}"
    [[ " ${SETTINGS_KEYS[*]} " == *" $key "* ]] || continue
    [[ -n "${FROM_ENV[$key]:-}" ]] && continue
    if [[ "$val" =~ ^\"(.*)\"[[:space:]]*$ || "$val" =~ ^\'(.*)\'[[:space:]]*$ ]]; then
      val="${BASH_REMATCH[1]}"
    fi
    printf -v "$key" '%s' "$val"
  done <"$ENV_FILE"
fi
AUTO_UPDATE="${AUTO_UPDATE:-off}"
AUTO_UPDATE_PIN="${AUTO_UPDATE_PIN:-}"
ALERT_WEBHOOK_URL="${ALERT_WEBHOOK_URL:-}"
ALERT_WEBHOOK_FORMAT="${ALERT_WEBHOOK_FORMAT:-json}"
ALERT_AUTH_TOKEN="${ALERT_AUTH_TOKEN:-}"
ALERT_NAME="${ALERT_NAME:-price-checker@$(hostname -s 2>/dev/null || hostname)}"
HEALTH_URL="${HEALTH_URL:-http://127.0.0.1:3100/api/health}"
DB="${SQLITE_PATH:-$SHARED/data/price-checker.db}"
DATA_DIR="$(dirname -- "$DB")"

case "$AUTO_UPDATE" in
  on | notify | off) ;;
  *) die "AUTO_UPDATE must be on, notify or off (got '${AUTO_UPDATE}')" ;;
esac
if [[ -n "$AUTO_UPDATE_PIN" && ! "$AUTO_UPDATE_PIN" =~ $TAG_RE ]]; then
  die "AUTO_UPDATE_PIN must look like vX.Y.Z (got '${AUTO_UPDATE_PIN}')"
fi
notify_check_config || exit 1

if [[ "$(id -u)" != 0 && -z "${AUTO_UPDATE_ALLOW_NON_ROOT:-}" ]]; then # the escape hatch is for tests
  die "must run as root (it switches releases and manages the service)"
fi

if [[ "$AUTO_UPDATE" == "off" && "$DO_ROLLBACK" == 0 ]]; then
  log "AUTO_UPDATE=off; nothing to do"
  exit 0
fi

# --- Helpers ------------------------------------------------------------------------
STAMP="$(date +%Y%m%d-%H%M%S)"
RUN_LOG=""
TMP_ITEMS=()
FLAG_SET=0
IN_SWITCH=0
# shellcheck disable=SC2317 # called from the EXIT trap
cleanup() {
  local rc=$?
  if [[ "$IN_SWITCH" == 1 ]]; then
    # Died between stopping the app and finishing verification or rollback.
    log "ERROR: auto-update stopped unexpectedly in the middle of a switch (exit ${rc})"
    send "[${ALERT_NAME}] URGENT: auto-update stopped unexpectedly during a release switch; the app may be down. Check: systemctl status ${SERVICE}; readlink ${CURRENT_LINK}" \
      "Price checker update ABORTED" "rotating_light" "urgent" || true
  fi
  [[ "$FLAG_SET" == 1 ]] && rm -f -- "$MAINTENANCE_FLAG"
  local item
  for item in ${TMP_ITEMS[@]+"${TMP_ITEMS[@]}"}; do rm -rf -- "$item"; done
}
trap cleanup EXIT

as_app() { runuser -u "$APP_USER" -- "$@"; }
# systemctl without the lock fd: nothing it starts may keep the deploy lock held.
svc() { systemctl "$@" 9>&-; }
APP_GROUP="$(id -gn "$APP_USER" 2>/dev/null || echo "$APP_USER")"

# Compare dotted versions (vX.Y.Z): true when $1 > $2.
ver_gt() { [[ "$1" != "$2" && "$(printf '%s\n%s\n' "$1" "$2" | sort -V | tail -n 1)" == "$1" ]]; }

release_of() { # basename of the release a link points to; empty when not a valid link
  local target
  target="$(readlink -- "$1" 2>/dev/null)" || return 0
  [[ -d "$1/" ]] || return 0
  basename -- "$target"
}

# Atomically point link $1 at releases/$2 (relative target, then rename over the link).
point_link() {
  local link="$1" tag="$2" tmp="$1.new-$$"
  ln -sfn -- "releases/$tag" "$tmp" && mv -Tf -- "$tmp" "$link"
}

send() { # MESSAGE TITLE TAGS PRIORITY; never fatal
  local rc=0
  notify_send "$@" || rc=$?
  case "$rc" in
    0) log "notification sent: $1" ;;
    2) log "ALERT_WEBHOOK_URL not set; not sending: $1" ;;
    *) log "WARNING: notification failed (HTTP ${NOTIFY_POST_CODE:-none}, curl exit ${NOTIFY_POST_RC})" ;;
  esac
  return 0
}

log_tail() { # last lines of this run's log, flattened, at most ~1500 characters
  [[ -n "$RUN_LOG" && -s "$RUN_LOG" ]] || return 0
  tail -n "${1:-12}" -- "$RUN_LOG" | cut -c 21- | tr '\n' '|' | sed 's/|$//; s/|/ | /g' | tail -c 1500
}

service_journal_tail() {
  command -v journalctl >/dev/null 2>&1 || return 0
  journalctl -u "$SERVICE" -n 15 --no-pager -o cat 2>/dev/null | tail -c 1200 | tr '\n' '|' | sed 's/|*$//; s/|/ | /g' || true
}

set_flag() {
  [[ "$DRY_RUN" == 1 ]] && return 0
  mkdir -p -- "$(dirname -- "$MAINTENANCE_FLAG")"
  printf 'auto-update %s (pid %s, %s)\n' "$1" "$$" "$(date '+%F %T')" >"$MAINTENANCE_FLAG"
  FLAG_SET=1
}
touch_flag() {
  if [[ "$FLAG_SET" == 1 ]]; then touch -- "$MAINTENANCE_FLAG" || true; fi
}
clear_flag() {
  [[ "$FLAG_SET" == 1 ]] && rm -f -- "$MAINTENANCE_FLAG"
  FLAG_SET=0
}

# Health probe: sets PROBE_CODE, PROBE_STATUS, PROBE_VERSION.
probe() {
  local f body
  f="$(mktemp)"
  PROBE_CODE="$(curl -sS --max-time 10 -o "$f" -w '%{http_code}' "$HEALTH_URL" 2>/dev/null)" || PROBE_CODE="000"
  [[ -n "$PROBE_CODE" ]] || PROBE_CODE="000"
  body="$(cat -- "$f" 2>/dev/null || true)"
  rm -f -- "$f"
  if command -v jq >/dev/null 2>&1; then
    PROBE_STATUS="$(printf '%s' "$body" | jq -rs 'last | if type == "object" then (.status // empty) else empty end' 2>/dev/null | head -n 1 || true)"
    PROBE_VERSION="$(printf '%s' "$body" | jq -rs 'last | if type == "object" then (.version // empty | tostring) else empty end' 2>/dev/null | head -n 1 || true)"
  else
    PROBE_STATUS="$(printf '%s' "$body" | sed -n 's/^[^"]*"status"[[:space:]]*:[[:space:]]*"\([a-z]*\)".*/\1/p' | head -n 1)"
    PROBE_VERSION="$(printf '%s' "$body" | sed -n 's/.*"version"[[:space:]]*:[[:space:]]*"\([0-9A-Za-z.+-]*\)".*/\1/p' | head -n 1)"
  fi
}
probe_healthy() { [[ "$PROBE_CODE" == "200" && "$PROBE_STATUS" =~ ^(ok|degraded)$ ]]; }

# Poll health until it is good or TIMEOUT passes. $2: expected version (without the
# "v") or empty. Sets VERIFY_REASON on failure.
wait_healthy() {
  local timeout="$1" expect="${2:-}" deadline
  deadline=$((SECONDS + timeout))
  VERIFY_REASON=""
  while :; do
    touch_flag
    probe
    if probe_healthy; then
      if [[ -n "$expect" && -n "$PROBE_VERSION" && "$PROBE_VERSION" != "$expect" ]]; then
        VERIFY_REASON="health answered for version ${PROBE_VERSION}, expected ${expect}"
        return 1
      fi
      log "health: HTTP ${PROBE_CODE}, status ${PROBE_STATUS}${PROBE_VERSION:+, version ${PROBE_VERSION}}"
      return 0
    fi
    if ((SECONDS >= deadline)); then
      VERIFY_REASON="no healthy answer within ${timeout}s (last: HTTP ${PROBE_CODE}, status ${PROBE_STATUS:-none})"
      return 1
    fi
    sleep "$VERIFY_INTERVAL"
  done
}

# Stop the service and confirm it is no longer active.
stop_service() {
  svc stop "$SERVICE" || return 1
  if svc is-active --quiet "$SERVICE"; then return 1; fi
  return 0
}

failed_tag_add() {
  [[ "$DRY_RUN" == 1 ]] && return 0
  grep -qxF -- "$1" "$FAILED_TAGS_FILE" 2>/dev/null || echo "$1" >>"$FAILED_TAGS_FILE"
}
failed_tag_remove() {
  [[ -f "$FAILED_TAGS_FILE" ]] || return 0
  grep -vxF -- "$1" "$FAILED_TAGS_FILE" >"$FAILED_TAGS_FILE.new" || true
  mv -f -- "$FAILED_TAGS_FILE.new" "$FAILED_TAGS_FILE"
}
is_failed_tag() { grep -qxF -- "$1" "$FAILED_TAGS_FILE" 2>/dev/null; }

# --- Start ---------------------------------------------------------------------------
if [[ "$DRY_RUN" == 1 ]]; then
  RUN_LOG="$(mktemp)"
  TMP_ITEMS+=("$RUN_LOG")
  log "DRY RUN: nothing will be changed"
else
  mkdir -p -- "$STATE_DIR/logs"
  chmod 700 -- "$STATE_DIR"
  RUN_LOG="$STATE_DIR/logs/run-$STAMP.log"
  : >"$RUN_LOG"
fi

[[ -d "$RELEASES" && -L "$CURRENT_LINK" ]] || die "$APP_BASE is not a release-directory install (no releases/ or current link); run scripts/migrate-to-release-layout.sh first"
[[ -d "$MIRROR" ]] || die "no repository mirror at $MIRROR; run scripts/migrate-to-release-layout.sh first"
CURRENT_TAG="$(release_of "$CURRENT_LINK")"
[[ -n "$CURRENT_TAG" ]] || die "$CURRENT_LINK does not point at a release directory"
PREVIOUS_TAG="$(release_of "$PREVIOUS_LINK")"

# --- Lock ----------------------------------------------------------------------------
if [[ "$DRY_RUN" == 1 ]]; then
  if [[ -e "$LOCK_FILE" ]] && ! flock -n "$LOCK_FILE" true 2>/dev/null; then
    log "the deploy lock is held right now (backup, update or manual deploy); a real run would wait up to ${LOCK_WAIT}s"
  fi
else
  exec 9>>"$LOCK_FILE"
  chmod 644 -- "$LOCK_FILE" # the backup unit (app user) opens it read-only to wait on it
  if ! flock -w "$LOCK_WAIT" 9; then
    die "could not get the deploy lock $LOCK_FILE within ${LOCK_WAIT}s (another update, a backup or a manual deploy is running)"
  fi
fi

# --- Manual rollback -----------------------------------------------------------------
if [[ "$DO_ROLLBACK" == 1 ]]; then
  [[ -n "$PREVIOUS_TAG" ]] || die "no previous release ($PREVIOUS_LINK is missing or broken); nothing to roll back to"
  [[ "$PREVIOUS_TAG" != "$CURRENT_TAG" ]] || die "previous and current are both $CURRENT_TAG"
  if [[ "$DRY_RUN" == 1 ]]; then
    log "would stop $SERVICE, point current at $PREVIOUS_TAG (now $CURRENT_TAG), start it and check health"
    log "would record $CURRENT_TAG as failed so nightly runs skip it; the database is NOT restored"
    exit 0
  fi
  log "rolling back: $CURRENT_TAG -> $PREVIOUS_TAG (code only; the database is not restored)"
  set_flag "rollback $CURRENT_TAG -> $PREVIOUS_TAG"
  IN_SWITCH=1
  stop_service || die "could not stop $SERVICE"
  point_link "$CURRENT_LINK" "$PREVIOUS_TAG" || die "could not repoint $CURRENT_LINK"
  point_link "$PREVIOUS_LINK" "$CURRENT_TAG" || log "WARNING: could not repoint $PREVIOUS_LINK"
  failed_tag_add "$CURRENT_TAG"
  svc start "$SERVICE" || true
  if wait_healthy "$VERIFY_TIMEOUT" "${PREVIOUS_TAG#v}"; then
    IN_SWITCH=0
    clear_flag
    send "[${ALERT_NAME}] Rolled back by hand: ${CURRENT_TAG} → ${PREVIOUS_TAG}. ${CURRENT_TAG} is skipped by nightly updates until it is removed from ${FAILED_TAGS_FILE}." \
      "Price checker rolled back" "leftwards_arrow_with_hook" "default"
    exit 0
  fi
  IN_SWITCH=0
  clear_flag
  log "ERROR: $PREVIOUS_TAG is not healthy after the rollback: $VERIFY_REASON"
  send "[${ALERT_NAME}] URGENT: manual rollback ${CURRENT_TAG} → ${PREVIOUS_TAG} is not healthy (${VERIFY_REASON}). Needs a human." \
    "Price checker rollback FAILED" "rotating_light" "urgent"
  exit 2
fi

# --- Pick the release ----------------------------------------------------------------
GIT_Q="$MIRROR" # repository the tags are read from
if [[ "$DRY_RUN" == 1 ]]; then
  # Fetch into a throwaway repository that borrows the mirror's objects, so the mirror
  # itself is not changed.
  GIT_Q="$(mktemp -d)"
  TMP_ITEMS+=("$GIT_Q")
  git init -q --bare "$GIT_Q"
  echo "$MIRROR/objects" >"$GIT_Q/objects/info/alternates"
  origin_url="$(git --git-dir="$MIRROR" config --get remote.origin.url)" || die "the mirror has no origin remote"
  if ! git --git-dir="$GIT_Q" fetch -q --no-tags "$origin_url" "+refs/heads/$MAIN_BRANCH:refs/heads/$MAIN_BRANCH" '+refs/tags/*:refs/tags/*' 2>&1; then
    die "git fetch from origin failed"
  fi
else
  if ! fetch_out="$(git --git-dir="$MIRROR" fetch -q --prune origin 2>&1)"; then
    log "git fetch: $fetch_out"
    send "[${ALERT_NAME}] Auto-update could not check for new releases: git fetch from GitHub failed. $(log_tail 3)" \
      "Price checker update check failed" "warning" "default"
    die "git fetch from origin failed"
  fi
fi
git --git-dir="$GIT_Q" rev-parse -q --verify "refs/heads/$MAIN_BRANCH^{commit}" >/dev/null ||
  die "the mirror has no $MAIN_BRANCH branch"

TARGET=""
SKIPPED_FAILED=()
while IFS= read -r tag; do
  [[ "$tag" =~ $TAG_RE ]] || continue # stable vX.Y.Z only; pre-releases are ignored
  ver_gt "$tag" "$CURRENT_TAG" || continue
  if [[ -n "$AUTO_UPDATE_PIN" ]] && ver_gt "$tag" "$AUTO_UPDATE_PIN"; then continue; fi
  if [[ "$RETRY_FAILED" == 0 ]] && is_failed_tag "$tag"; then
    SKIPPED_FAILED+=("$tag")
    continue
  fi
  TARGET="$tag" # input is sorted ascending, so the last match is the highest
done < <(git --git-dir="$GIT_Q" for-each-ref --format='%(refname:strip=2)' refs/tags | sort -V)

if ((${#SKIPPED_FAILED[@]})); then
  log "skipping ${SKIPPED_FAILED[*]}: rolled back before (run with --retry-failed, or remove from $FAILED_TAGS_FILE, to try again)"
fi
if [[ -z "$TARGET" ]]; then
  log "up to date: running $CURRENT_TAG${AUTO_UPDATE_PIN:+ (pinned to $AUTO_UPDATE_PIN)}"
  exit 0
fi
FROM="$CURRENT_TAG"
TO="$TARGET"
if ! git --git-dir="$GIT_Q" merge-base --is-ancestor "refs/tags/$TO^{commit}" "refs/heads/$MAIN_BRANCH"; then
  log "ERROR: $TO is not reachable from $MAIN_BRANCH; refusing to deploy it"
  send "[${ALERT_NAME}] Not updating to ${TO}: the tag is not on ${MAIN_BRANCH}." "Price checker update refused" "warning" "high"
  exit 1
fi
log "newer release: $FROM -> $TO"

# --- Notify-only mode ----------------------------------------------------------------
if [[ "$AUTO_UPDATE" == "notify" ]]; then
  if [[ "$(cat -- "$NOTIFIED_FILE" 2>/dev/null || true)" == "$TO" ]]; then
    log "AUTO_UPDATE=notify: $TO already announced"
  elif [[ "$DRY_RUN" == 1 ]]; then
    log "would send: ${TO} available (running ${FROM})"
  else
    send "[${ALERT_NAME}] ${TO} available (running ${FROM}). AUTO_UPDATE=notify: install it with: sudo AUTO_UPDATE=on ${OPS_BIN}/auto-update.sh" \
      "Price checker ${TO} available" "package" "default"
    echo "$TO" >"$NOTIFIED_FILE"
  fi
  exit 0
fi

# --- Preflight -----------------------------------------------------------------------
preflight_fail() {
  log "ERROR: preflight: $1"
  [[ "$DRY_RUN" == 1 ]] && exit 1
  send "[${ALERT_NAME}] Update to ${TO} not started: $1 (live app unchanged on ${FROM})" \
    "Price checker update not started" "warning" "high"
  exit 1
}
for tool in git flock curl runuser systemctl sqlite3 du df timeout; do
  command -v "$tool" >/dev/null 2>&1 || preflight_fail "required tool missing: $tool"
done
as_app env PATH="$BUILD_PATH" sh -c 'command -v npm && command -v node && command -v sqlite3' >/dev/null 2>&1 ||
  preflight_fail "npm, node or sqlite3 is not on the build PATH for $APP_USER"
[[ -f "$DB" ]] || preflight_fail "database not found: $DB"
if [[ -e "$RELEASES/$TO" && "$TO" == "$PREVIOUS_TAG" ]]; then
  preflight_fail "$RELEASES/$TO exists and is the previous release; move it away by hand first"
fi
release_kb="$(du -sk -- "$RELEASES/$CURRENT_TAG/" | awk '{print $1}')"
db_kb="$(( ($(stat -c %s -- "$DB") + 1023) / 1024 ))"
need_kb="$(( (release_kb + db_kb) * 12 / 10 + 262144 ))" # +20 % and 256 MiB for npm's cache
avail_kb="$(df -Pk -- "$APP_BASE" | awk 'NR == 2 {print $4}')"
if ((avail_kb < need_kb)); then
  preflight_fail "not enough disk space on $APP_BASE: $((avail_kb / 1024)) MiB free, need about $((need_kb / 1024)) MiB (a release plus a database copy)"
fi
probe
probe_healthy || preflight_fail "the app is not healthy before the update (HTTP ${PROBE_CODE}, status ${PROBE_STATUS:-none})"
log "preflight ok: ${avail_kb} KiB free, need ~${need_kb} KiB; health ${PROBE_STATUS}"

if [[ "$DRY_RUN" == 1 ]]; then
  log "would build $TO in $RELEASES/$TO.tmp as $APP_USER (npm ci && npm run build, SQLITE_PATH on a throwaway database)"
  log "would stop $SERVICE, copy $DB to $PRE_DIR/ with VACUUM INTO, point current at $TO, start it and check $HEALTH_URL for up to ${VERIFY_TIMEOUT}s"
  log "on failure: point current back at $FROM, restore that copy (failed database files moved aside) and notify"
  exit 0
fi

# --- Build ---------------------------------------------------------------------------
build_fail() {
  log "ERROR: build of $TO failed: $1"
  rm -rf -- "$RELEASES/$TO.tmp"
  send "[${ALERT_NAME}] Update to ${TO} failed during build (live app unchanged on ${FROM}): $1. Log: $(log_tail 12)" \
    "Price checker update failed" "warning" "high"
  exit 1
}
for d in "$SHARED" "$RELEASES"; do chmod 755 -- "$d"; done
install -d -o "$APP_USER" -g "$APP_GROUP" -m 700 -- "$PRE_DIR" "$BUILD_HOME"
# Leftovers from an interrupted run, and a stale copy of the target (not current or previous).
for d in "$RELEASES"/*.tmp; do
  [[ -d "$d" ]] && { log "removing leftover $d"; rm -rf -- "$d"; }
done
if [[ -e "$RELEASES/$TO" ]]; then
  log "removing stale $RELEASES/$TO (neither current nor previous); it is rebuilt from the tag"
  rm -rf -- "${RELEASES:?}/$TO"
fi

TMP_REL="$RELEASES/$TO.tmp"
log "building $TO in $TMP_REL"
git -c advice.detachedHead=false clone -q --no-hardlinks --depth 1 --branch "$TO" "file://$GIT_Q" "$TMP_REL" 2>&1 || build_fail "git clone of $TO failed"
want="$(git --git-dir="$GIT_Q" rev-parse "refs/tags/$TO^{commit}")"
got="$(git -C "$TMP_REL" rev-parse HEAD)"
[[ "$want" == "$got" ]] || build_fail "checked-out commit $got is not $TO ($want)"
# Keep the logo URL of releases before 1.3.0 working: public/kiosk-screensaver.png -> shared.
mkdir -p -- "$TMP_REL/public"
ln -sfn -- "$SHARED/public/kiosk-screensaver.png" "$TMP_REL/public/kiosk-screensaver.png"
chown -R -- "$APP_USER:$APP_GROUP" "$TMP_REL"

BUILD_DB_DIR="$(mktemp -d "${TMPDIR:-/tmp}/price-checker-build-XXXXXX")"
TMP_ITEMS+=("$BUILD_DB_DIR")
chown -- "$APP_USER:$APP_GROUP" "$BUILD_DB_DIR"
# The build imports the database module, which opens and migrates SQLITE_PATH: point it
# at a throwaway file. env -i keeps root's environment (and .env values) out of the build.
build_rc=0
# shellcheck disable=SC2016 # $1 is expanded by the inner sh
as_app env -i HOME="$BUILD_HOME" PATH="$BUILD_PATH" LANG=C.UTF-8 NEXT_TELEMETRY_DISABLED=1 \
  SQLITE_PATH="$BUILD_DB_DIR/build.db" \
  timeout "$BUILD_TIMEOUT" sh -c 'cd "$1" && npm ci --no-audit --no-fund && npm run build' build "$TMP_REL" \
  9>&- 2>&1 | while IFS= read -r l; do log "build: $l"; done || build_rc=$?
((build_rc == 0)) || build_fail "npm ci / npm run build exited with status $build_rc"
[[ -f "$TMP_REL/.next/BUILD_ID" ]] || build_fail "the build produced no .next/BUILD_ID"
mv -T -- "$TMP_REL" "$RELEASES/$TO" || build_fail "could not rename $TMP_REL"
log "built $RELEASES/$TO"

# --- Switch --------------------------------------------------------------------------
set_flag "$FROM -> $TO"
IN_SWITCH=1
PRE_COPY="$PRE_DIR/price-checker-$STAMP-$FROM-to-$TO.db"

abort_before_switch() { # nothing switched yet: start the old release again
  log "ERROR: $1"
  as_app rm -f -- "$PRE_COPY" "$PRE_COPY-wal" "$PRE_COPY-shm" || true
  svc start "$SERVICE" || true
  local note="restarted on ${FROM}"
  wait_healthy "$VERIFY_TIMEOUT" "" || note="restarted on ${FROM} but NOT healthy: ${VERIFY_REASON}"
  IN_SWITCH=0
  clear_flag
  send "[${ALERT_NAME}] Update to ${TO} aborted: $1 (${note}). Log: $(log_tail 8)" \
    "Price checker update aborted" "warning" "high"
  exit 1
}

log "stopping $SERVICE"
stop_service || abort_before_switch "could not stop $SERVICE"
touch_flag
# The app is stopped, so this copy is exactly the database the old release left.
sq="'"
copy_sql="'${PRE_COPY//$sq/$sq$sq}'"
log "copying the database to $PRE_COPY"
as_app sqlite3 -cmd ".timeout 30000" "$DB" "VACUUM INTO $copy_sql" ||
  abort_before_switch "pre-update database copy (VACUUM INTO) failed"
as_app sqlite3 "$PRE_COPY" "PRAGMA journal_mode=DELETE;" >/dev/null ||
  abort_before_switch "could not set the journal mode of the pre-update copy"
check="$(as_app sqlite3 "$PRE_COPY" "PRAGMA quick_check;" 2>&1)" || check="quick_check failed to run: $check"
[[ "$check" == "ok" ]] || abort_before_switch "quick_check on the pre-update copy: $(printf '%s' "$check" | head -n 3)"
touch_flag

log "switching current: $FROM -> $TO"
point_link "$CURRENT_LINK" "$TO" || abort_before_switch "could not repoint $CURRENT_LINK"
log "starting $SERVICE on $TO (migrations run on first start)"
start_ok=1
svc start "$SERVICE" || start_ok=0

if ((start_ok)) && wait_healthy "$VERIFY_TIMEOUT" "${TO#v}"; then
  point_link "$PREVIOUS_LINK" "$FROM" || log "WARNING: could not repoint $PREVIOUS_LINK"
  PREVIOUS_TAG="$FROM"
  CURRENT_TAG="$TO"
  failed_tag_remove "$TO"
  IN_SWITCH=0
  clear_flag
  log "updated $FROM -> $TO"
  send "[${ALERT_NAME}] Updated ${FROM} → ${TO}" "Price checker updated" "arrow_up" "default"
  rm -f -- "$NOTIFIED_FILE"
  update_ok=1
else
  update_ok=0
  ((start_ok)) || VERIFY_REASON="systemctl start $SERVICE failed"
  FAIL_REASON="$VERIFY_REASON"
  log "ERROR: $TO failed verification: $FAIL_REASON"
  JOURNAL_TAIL="$(service_journal_tail)"
  [[ -n "$JOURNAL_TAIL" ]] && log "service log: $JOURNAL_TAIL"
  failed_tag_add "$TO"

  # --- Roll back -----------------------------------------------------------------------
  rollback_fail() {
    log "ERROR: rollback failed: $1"
    IN_SWITCH=0
    clear_flag # let health-alert.sh report the outage from now on
    send "[${ALERT_NAME}] URGENT: update to ${TO} failed (${FAIL_REASON}) and the rollback to ${FROM} failed: $1. Needs a human. Log: $(log_tail 10)" \
      "Price checker rollback FAILED" "rotating_light" "urgent"
    exit 2
  }
  log "rolling back to $FROM"
  touch_flag
  stop_service || rollback_fail "could not stop $SERVICE"
  point_link "$CURRENT_LINK" "$FROM" || rollback_fail "could not repoint $CURRENT_LINK to $FROM"
  # Move the failed version's database files aside (never deleted), then restore the copy.
  ASIDE="$DATA_DIR/failed-update-$STAMP-$TO"
  as_app mkdir -m 700 -- "$ASIDE" || rollback_fail "could not create $ASIDE (app left stopped)"
  for f in "$DB" "$DB-wal" "$DB-shm"; do
    if as_app test -e "$f" || as_app test -L "$f"; then
      as_app mv -- "$f" "$ASIDE/" || rollback_fail "could not move $f aside (app left stopped)"
    fi
  done
  for f in "$DB" "$DB-wal" "$DB-shm"; do
    if as_app test -e "$f" || as_app test -L "$f"; then rollback_fail "$f is still there (app left stopped)"; fi
  done
  log "moved the failed database files to $ASIDE"
  as_app cp -- "$PRE_COPY" "$DB" || rollback_fail "could not restore $PRE_COPY (app left stopped)"
  as_app chmod 600 -- "$DB" || true
  log "restored the database from $PRE_COPY"
  svc start "$SERVICE" || rollback_fail "systemctl start $SERVICE failed on $FROM"
  wait_healthy "$VERIFY_TIMEOUT" "${FROM#v}" || rollback_fail "$FROM is not healthy either: $VERIFY_REASON"
  IN_SWITCH=0
  clear_flag
  log "rolled back to $FROM"
  send "[${ALERT_NAME}] Update to ${TO} failed health check, rolled back to ${FROM}: ${FAIL_REASON}. ${TO} is skipped until a newer tag or --retry-failed. Failed database files: ${ASIDE}. Log: $(log_tail 10)" \
    "Price checker update rolled back" "warning" "high"
fi

# --- Clean up ------------------------------------------------------------------------
prune_releases() {
  local -a tags=() keep=()
  local d t n
  for d in "$RELEASES"/*/; do
    t="$(basename -- "$d")"
    [[ "$t" =~ $TAG_RE ]] && tags+=("$t")
  done
  ((${#tags[@]})) || return 0
  [[ -n "$CURRENT_TAG" ]] && keep+=("$CURRENT_TAG")
  [[ -n "$PREVIOUS_TAG" && "$PREVIOUS_TAG" != "$CURRENT_TAG" ]] && keep+=("$PREVIOUS_TAG")
  while IFS= read -r t; do # newest first
    ((${#keep[@]} < KEEP_RELEASES)) || break
    [[ " ${keep[*]} " == *" $t "* ]] || keep+=("$t")
  done < <(printf '%s\n' "${tags[@]}" | sort -rV)
  for t in "${tags[@]}"; do
    [[ " ${keep[*]} " == *" $t "* ]] && continue
    [[ "$t" == "$CURRENT_TAG" || "$t" == "$PREVIOUS_TAG" ]] && continue # belt and braces
    log "pruning release $t"
    rm -rf -- "${RELEASES:?}/$t"
  done
  n="${#keep[@]}"
  log "releases kept ($n): ${keep[*]}"
}
prune_db_copies() {
  local -a files=()
  local f i excess
  while IFS= read -r f; do files+=("$f"); done < <(as_app find "$PRE_DIR" -maxdepth 1 -type f -name 'price-checker-*.db' | sort)
  excess=$((${#files[@]} - KEEP_DB_BACKUPS))
  for ((i = 0; i < excess; i++)); do
    log "pruning pre-update copy ${files[$i]}"
    as_app rm -f -- "${files[$i]}"
  done
}
install_ops_scripts() { # root-owned copies from the deployed tag (read from the root-owned mirror)
  [[ -d "$OPS_BIN" ]] || return 0
  local f dest tmp
  mkdir -p -- "$OPS_BIN/lib"
  for f in auto-update.sh health-alert.sh backup-db.sh lib/notify.sh; do
    dest="$OPS_BIN/$f"
    tmp="$dest.new-$$"
    if ! git --git-dir="$MIRROR" show "refs/tags/$TO:scripts/$f" >"$tmp" 2>/dev/null || ! bash -n "$tmp"; then
      rm -f -- "$tmp"
      log "WARNING: could not install scripts/$f from $TO into $OPS_BIN; keeping the old copy"
      continue
    fi
    if cmp -s -- "$tmp" "$dest"; then
      rm -f -- "$tmp"
      continue
    fi
    chmod 755 -- "$tmp"
    mv -f -- "$tmp" "$dest"
    log "installed scripts/$f from $TO into $OPS_BIN"
  done
}

prune_releases || log "WARNING: pruning releases failed"
prune_db_copies || log "WARNING: pruning pre-update copies failed"
find "$STATE_DIR/logs" -maxdepth 1 -type f -name 'run-*.log' | sort | head -n -30 | xargs -r rm -f --
if [[ "$update_ok" == 1 ]]; then
  install_ops_scripts || log "WARNING: installing ops scripts failed"
  exit 0
fi
exit 1
