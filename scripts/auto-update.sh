#!/usr/bin/env bash
# Nightly self-updater for a release-directory install (see "Automatic updates" in
# docs/on-prem-deployment.md). Runs as root from deploy/price-checker-auto-update.timer.
#
#   /opt/pricechecker/                 root:root 755
#     repo.git/                        root-owned bare mirror of the GitHub repo (main + tags)
#     releases/<tag>/                  one release (source + node_modules + build),
#                                      root:pricechecker, read-only for the app except .next/cache
#     current -> releases/<tag>        the release the service runs
#     previous -> releases/<tag>       the release that ran before it (rollback target)
#     shared/                          root:pricechecker 750 (the build user cannot enter it)
#       .env                           settings (root:pricechecker 640)
#       data/                          SQLite database (pricechecker 700)
#       public/                        uploaded kiosk logo (pricechecker)
#       pre-update/                    database copies taken right before each update
#       state/switch-in-progress       journal of a release switch (root); see "Crash safety".
#                                      While it exists the app pauses syncs, whatever its age
#       state/sync-paused              while present (and < 30 min old) the app answers
#                                      POST /api/sync/products with 503 + Retry-After
#       deploy.lock                    flock shared with the backup unit
#     bin/                             root-owned copies of the ops scripts (this one too)
#   /etc/price-checker/auto-update.conf  root-owned: repository URL, tag signature checks
#
# One run:
#   1. read settings; take the deploy lock (flock), so runs, backups and manual deploys
#      never overlap; only then read current/previous and the release list
#   2. an interrupted switch (state/switch-in-progress) is resumed first, whatever
#      AUTO_UPDATE says (a configuration error is alerted, not fatal, then; the run still
#      exits 1 afterwards): verified and committed, or rolled back; then the run ends. A
#      missing `current` is recreated on the release the journal says is live, if that
#      release is there and valid
#   3. AUTO_UPDATE=on needs tag signatures (AUTO_UPDATE_ALLOWED_SIGNERS) unless the root
#      config says AUTO_UPDATE_ALLOW_UNSIGNED=1; otherwise alert and stop
#   4. fetch main and tags from the configured URL (timeout 300 s); take the highest
#      stable vX.Y.Z tag above the running release that is on main, not rolled back
#      before, at most AUTO_UPDATE_PIN, signed (when required) and whose package.json
#      says the tag's version (a signature counts only when it is an SSH signature, the
#      only signature block, on an annotated tag object whose tag name is this tag; an
#      OpenPGP signature never counts). A tag failing a check is skipped (logged once) and
#      never blocks a lower valid one. Never a downgrade.
#   5. notify mode: send "vB available" once per tag and stop.
#   6. preflight: tools, fs.protected_hardlinks=1, the build user (not root, not the app
#      user; cron and at refuse its jobs: CRON_ALLOW/CRON_DENY, AT_ALLOW/AT_DENY), the
#      resume unit enabled and the app unit's ExecCondition= checking the journal and the
#      start permit, leftovers of interrupted builds removed, free disk on each
#      filesystem (release + 2 x (database + WAL)), current health, and the sync gate as
#      the running app reports it in /api/health (on, with our flag and journal; for a
#      release before 1.3.0, the unit's Environment= and EnvironmentFile= settings).
#      Alerts once per tag and reason.
#   7. build releases/<tag>.tmp as the build user (pricechecker-build, no access to
#      shared/ or other releases), with a throwaway SQLITE_PATH and a per-build npm cache,
#      under timeout --kill-after. Then, before root touches anything in it: every
#      build-user process is gone (one still running fails the build) and its cron/at
#      jobs are removed (confirmed, or the build fails), ACLs are stripped, no file has a
#      hard link outside the tree, the tree is root:pricechecker and read-only for the
#      app, and no path root writes to is a symlink (one is fails the build).
#   8. switch, journalled phase by phase (each phase written and fsynced before the step
#      it names): pause syncs and alerts, stop the app, copy the database with VACUUM INTO
#      (+ quick_check, size and hash recorded), switch `current` (directory fsynced), start
#      the app. The free space for the copy and a rollback is checked again right before.
#      While the journal exists the app unit's ExecCondition= lets only the updater start
#      the app (start permit UPDATER_START_FLAG, see "Start permit"): never a boot, never
#      the old release behind its back. A start the condition skipped counts as failed.
#   9. verify /api/health: a healthy answer within VERIFY_TIMEOUT, then VERIFY_PROBES
#      consecutive healthy answers VERIFY_PROBE_INTERVAL apart, each reporting the tag's
#      version (required from v1.3.0; older releases may report none) and the sync gate
#      on our flag and journal (from v1.3.0)
#  10. on failure: stop, switch back, stage the pre-update copy next to the database,
#      quick_check and fsync it, move the failed database files aside (-wal/-shm first),
#      rename the staged copy into place, fsync it and both directories (again on every
#      resume; a failed fsync holds), start and verify. If that fails too: urgent alert
#      (journal kept). Until `committed`, every failure rolls back in full.
#  11. flush the release and `current` to disk, commit (journalled) and only then un-pause
#      syncs; prune old releases and copies,
#      install the ops scripts from the same commit the release was built from
#
# Usage: auto-update.sh [--dry-run] [--retry-failed]
#        auto-update.sh --rollback [--dry-run]
#        auto-update.sh --resume
#   --dry-run       say what would happen; change nothing (fetches into a throwaway repo)
#   --retry-failed  also consider tags whose update was rolled back before
#   --rollback      switch the code back to the `previous` release now (no database
#                   restore; see the docs) and stop nightly runs from re-installing the
#                   abandoned tag. With an interrupted switch pending, finishes that
#                   switch backwards instead (and stops). Works whatever AUTO_UPDATE is.
#   --resume        only resolve an interrupted switch, if there is one; never fetch or
#                   update (deploy/price-checker-update-resume.service runs it at boot).
#                   Any failure (exit non-zero) sends one urgent alert.
#
# Settings (environment wins over shared/.env; only these keys are read from the file,
# and the file is parsed, never executed):
#   AUTO_UPDATE           on | notify | off (default off)
#   AUTO_UPDATE_PIN       optional vX.Y.Z: never update past this tag
#   ALERT_WEBHOOK_URL, ALERT_WEBHOOK_FORMAT, ALERT_AUTH_TOKEN, ALERT_NAME
#                         same as scripts/health-alert.sh (scripts/lib/notify.sh)
#   HEALTH_URL            default http://127.0.0.1:3100/api/health
#   SQLITE_PATH           default $APP_BASE/shared/data/price-checker.db
# Root configuration, only from AUTO_UPDATE_CONF (default /etc/price-checker/auto-update.conf;
# must be owned by root and not writable by group or others; parsed, never executed):
#   AUTO_UPDATE_REPO_URL             repository to fetch (default the public GitHub URL)
#   AUTO_UPDATE_ALLOWED_SIGNERS      root-owned ssh allowed-signers file; when set, only
#                                    tags with a valid SSH signature from it are deployed
#   AUTO_UPDATE_VERIFY_SIGNATURES    default 1 with a signers file, else 0; 0 turns the
#                                    check off explicitly, 1 without a file is refused
#   AUTO_UPDATE_ALLOW_UNSIGNED       1: allow AUTO_UPDATE=on without signature checks
#                                    (refused and alerted otherwise)
# Paths and tuning (environment only): APP_BASE (/opt/pricechecker), APP_USER
# (pricechecker), BUILD_USER (pricechecker-build), SERVICE (price-checker), MAIN_BRANCH
# (main), STATE_DIR ($STATE_DIRECTORY or /var/lib/price-checker-update), MAINTENANCE_FLAG
# (/run/price-checker/maintenance), UPDATER_START_FLAG (/run/price-checker/updater-start,
# must match the app unit's ExecCondition=), RESUME_UNIT (price-checker-update-resume),
# CRON_ALLOW, CRON_DENY, AT_ALLOW, AT_DENY (/etc/cron.allow, ...), CRON_SPOOL_DIRS
# (/var/spool/cron/crontabs /var/spool/cron/tabs /var/spool/cron), SYNC_PAUSE_FILE
# ($APP_BASE/shared/state/sync-paused; the app must report the same in /api/health),
# VERIFY_TIMEOUT (180), VERIFY_INTERVAL (5), VERIFY_PROBES (3), VERIFY_PROBE_INTERVAL
# (20), LOCK_WAIT (1800), FETCH_TIMEOUT (300), BUILD_TIMEOUT (2700), KEEP_RELEASES (3),
# KEEP_DB_BACKUPS (3), KEEP_FAILED_DB (2), BUILD_PATH (system PATH for the build).
#
# Exit status: 0 nothing to do, notified, or updated; 1 an update or check failed (the
# live app was left on, or put back on, the old release), or a configuration error (also
# after an interrupted switch was resolved despite it); 2 the rollback failed too, or a
# switch is held.
set -euo pipefail
umask 022

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source-path=SCRIPTDIR source=lib/notify.sh
. "$SCRIPT_DIR/lib/notify.sh"
# Commands run as the app or build user inherit the working directory; one they cannot
# enter (sudo from a home directory) makes find, git and npm fail or warn.
cd /

RUN_LOG=""
log() {
  echo "auto-update: $*"
  if [[ -n "$RUN_LOG" ]]; then printf '%s %s\n' "$(date '+%F %T')" "$*" >>"$RUN_LOG" 2>/dev/null || true; fi
}
die() {
  log "ERROR: $*"
  exit 1
}

DRY_RUN=0
RETRY_FAILED=0
DO_ROLLBACK=0
DO_RESUME=0
for arg in "$@"; do
  case "$arg" in
    --dry-run) DRY_RUN=1 ;;
    --retry-failed) RETRY_FAILED=1 ;;
    --rollback) DO_ROLLBACK=1 ;;
    --resume) DO_RESUME=1 ;;
    -h | --help)
      sed -n '2,/^set -euo/p' "${BASH_SOURCE[0]}" | sed '$d; s/^# \{0,1\}//'
      exit 0
      ;;
    *) die "unknown argument: $arg (see --help)" ;;
  esac
done
if [[ "$DO_RESUME" == 1 && "$DO_ROLLBACK" == 1 ]]; then die "--resume and --rollback do not go together"; fi

# --- Paths --------------------------------------------------------------------------
APP_BASE="${APP_BASE:-/opt/pricechecker}"
APP_BASE="${APP_BASE%/}"
APP_USER="${APP_USER:-pricechecker}"
BUILD_USER="${BUILD_USER:-pricechecker-build}"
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
SHARED_STATE="$SHARED/state"
JOURNAL="$SHARED_STATE/switch-in-progress"
SYNC_PAUSE_FILE="${SYNC_PAUSE_FILE:-$SHARED_STATE/sync-paused}"
CONF_FILE="${AUTO_UPDATE_CONF:-/etc/price-checker/auto-update.conf}"
if [[ -n "${STATE_DIR:-}" ]]; then
  :
elif [[ -n "${STATE_DIRECTORY:-}" ]]; then
  STATE_DIR="${STATE_DIRECTORY%%:*}" # set by systemd from StateDirectory=
else
  STATE_DIR="/var/lib/price-checker-update"
fi
FAILED_TAGS_FILE="$STATE_DIR/failed-tags"
NOTIFIED_FILE="$STATE_DIR/notified-available"
ALERTED_FILE="$STATE_DIR/last-failure-alert"
MAINTENANCE_FLAG="${MAINTENANCE_FLAG:-/run/price-checker/maintenance}"
# Start permit: while the switch journal exists, the app unit's ExecCondition= lets a start
# through only with this file (see "Start permit" below). It lives in /run, so it never
# survives a reboot.
START_FLAG="${UPDATER_START_FLAG:-/run/price-checker/updater-start}"
RESUME_UNIT="${RESUME_UNIT:-price-checker-update-resume}"
CRON_ALLOW="${CRON_ALLOW:-/etc/cron.allow}" CRON_DENY="${CRON_DENY:-/etc/cron.deny}"
CRON_SPOOL_DIRS="${CRON_SPOOL_DIRS:-/var/spool/cron/crontabs /var/spool/cron/tabs /var/spool/cron}"
AT_ALLOW="${AT_ALLOW:-/etc/at.allow}" AT_DENY="${AT_DENY:-/etc/at.deny}"
declare -A TUNING_DEFAULTS=([VERIFY_TIMEOUT]=180 [VERIFY_INTERVAL]=5 [VERIFY_PROBES]=3 [VERIFY_PROBE_INTERVAL]=20
  [LOCK_WAIT]=1800 [FETCH_TIMEOUT]=300 [BUILD_TIMEOUT]=2700 [KEEP_RELEASES]=3 [KEEP_DB_BACKUPS]=3 [KEEP_FAILED_DB]=2)
for v in "${!TUNING_DEFAULTS[@]}"; do printf -v "$v" '%s' "${!v:-${TUNING_DEFAULTS[$v]}}"; done
BUILD_PATH="${BUILD_PATH:-/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin}"
TAG_RE='^v(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)$'
# Releases from this one on report their version in /api/health; older ones may not.
FIRST_VERSIONED_TAG="v1.3.0"
DEFAULT_REPO_URL="https://github.com/gamerg21/pricechecker.git"
NON_ROOT_TEST="${AUTO_UPDATE_ALLOW_NON_ROOT:-}" # tests only

if [[ "$(id -u)" != 0 && -z "$NON_ROOT_TEST" ]]; then
  die "must run as root (it switches releases and manages the service)"
fi

# A configuration error stops the run, except while a switch journal waits to be resolved:
# then it is logged, a safe default is used, the journal is resolved (nothing else is done)
# and the error is alerted.
CONFIG_ERRORS=()
config_error() { # MESSAGE
  if [[ -e "$JOURNAL" ]]; then
    log "WARNING: configuration error: $1; using a safe default to resolve the interrupted switch first"
    CONFIG_ERRORS+=("$1")
    return 0
  fi
  die "$1"
}

for v in VERIFY_TIMEOUT VERIFY_INTERVAL VERIFY_PROBES VERIFY_PROBE_INTERVAL LOCK_WAIT FETCH_TIMEOUT \
  BUILD_TIMEOUT KEEP_RELEASES KEEP_DB_BACKUPS KEEP_FAILED_DB; do
  if [[ ! "${!v}" =~ ^[1-9][0-9]*$ ]]; then
    config_error "$v must be a positive integer (got '${!v}')"
    printf -v "$v" '%s' "${TUNING_DEFAULTS[$v]}"
  fi
done
if ((KEEP_RELEASES < 2)); then
  config_error "KEEP_RELEASES must be at least 2 (current and previous)"
  KEEP_RELEASES="${TUNING_DEFAULTS[KEEP_RELEASES]}"
fi

# --- Settings ------------------------------------------------------------------------
# parse_kv FILE USE_ENV KEY...: KEY=VALUE lines (optionally "export KEY=..."), surrounding
# quotes stripped. Only the listed keys are taken; nothing is evaluated. Later lines win,
# like systemd. USE_ENV=1: a key already set in the environment keeps that value.
parse_kv() {
  local file="$1" use_env="$2" line key val
  shift 2
  local -A wanted=() from_env=()
  for key in "$@"; do
    wanted[$key]=1
    if [[ "$use_env" == 1 && -n "${!key+x}" ]]; then from_env[$key]=1; fi
  done
  while IFS= read -r line || [[ -n "$line" ]]; do
    line="${line%$'\r'}"
    [[ "$line" =~ ^[[:space:]]*(export[[:space:]]+)?([A-Za-z_][A-Za-z0-9_]*)=(.*)$ ]] || continue
    key="${BASH_REMATCH[2]}"
    val="${BASH_REMATCH[3]}"
    [[ -n "${wanted[$key]:-}" && -z "${from_env[$key]:-}" ]] || continue
    if [[ "$val" =~ ^\"(.*)\"[[:space:]]*$ || "$val" =~ ^\'(.*)\'[[:space:]]*$ ]]; then
      val="${BASH_REMATCH[1]}"
    fi
    printf -v "$key" '%s' "$val"
  done <"$file"
}

# A file root can trust: a regular file (not a link) owned by the running user (root)
# and not writable by group or others.
trusted_file() {
  local f="$1" mode
  [[ -f "$f" && ! -L "$f" ]] || return 1
  [[ "$(stat -c %u -- "$f")" == "$(id -u)" ]] || return 1
  mode="$(stat -c %a -- "$f")"
  (((8#$mode & 8#022) == 0))
}

if [[ -r "$ENV_FILE" ]]; then
  parse_kv "$ENV_FILE" 1 AUTO_UPDATE AUTO_UPDATE_PIN ALERT_WEBHOOK_URL ALERT_WEBHOOK_FORMAT \
    ALERT_AUTH_TOKEN ALERT_NAME HEALTH_URL SQLITE_PATH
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

# Root configuration: never from the environment, .env, or the app's checkout.
unset AUTO_UPDATE_REPO_URL AUTO_UPDATE_VERIFY_SIGNATURES AUTO_UPDATE_ALLOWED_SIGNERS AUTO_UPDATE_ALLOW_UNSIGNED
if [[ -e "$CONF_FILE" || -L "$CONF_FILE" ]]; then
  if trusted_file "$CONF_FILE"; then
    parse_kv "$CONF_FILE" 0 AUTO_UPDATE_REPO_URL AUTO_UPDATE_VERIFY_SIGNATURES AUTO_UPDATE_ALLOWED_SIGNERS \
      AUTO_UPDATE_ALLOW_UNSIGNED
  else
    config_error "$CONF_FILE must be a regular file owned by root and not writable by group or others"
  fi
fi
REPO_URL="${AUTO_UPDATE_REPO_URL:-$DEFAULT_REPO_URL}"
ALLOWED_SIGNERS="${AUTO_UPDATE_ALLOWED_SIGNERS:-}"
# Signature checks are on as soon as an allowed-signers file is configured.
if [[ -n "$ALLOWED_SIGNERS" ]]; then VERIFY_SIGNATURES="${AUTO_UPDATE_VERIFY_SIGNATURES:-1}"; else VERIFY_SIGNATURES="${AUTO_UPDATE_VERIFY_SIGNATURES:-0}"; fi
ALLOW_UNSIGNED="${AUTO_UPDATE_ALLOW_UNSIGNED:-0}"
if [[ -z "$REPO_URL" || "$REPO_URL" =~ [[:space:]] ]]; then
  config_error "AUTO_UPDATE_REPO_URL in $CONF_FILE is empty or contains whitespace"
  REPO_URL="$DEFAULT_REPO_URL"
fi
case "$VERIFY_SIGNATURES$ALLOW_UNSIGNED" in
  [01][01]) ;;
  *)
    config_error "AUTO_UPDATE_VERIFY_SIGNATURES and AUTO_UPDATE_ALLOW_UNSIGNED in $CONF_FILE must be 0 or 1"
    VERIFY_SIGNATURES=1 ALLOW_UNSIGNED=0
    ;;
esac

case "$AUTO_UPDATE" in
  on | notify | off) ;;
  *)
    config_error "AUTO_UPDATE must be on, notify or off (got '${AUTO_UPDATE}')"
    AUTO_UPDATE=off
    ;;
esac
if [[ -n "$AUTO_UPDATE_PIN" && ! "$AUTO_UPDATE_PIN" =~ $TAG_RE ]]; then
  config_error "AUTO_UPDATE_PIN must look like vX.Y.Z (got '${AUTO_UPDATE_PIN}')"
  AUTO_UPDATE_PIN=""
fi
if ! notify_check_config; then
  [[ -e "$JOURNAL" ]] || exit 1
  config_error "ALERT_WEBHOOK_URL or ALERT_AUTH_TOKEN contains a newline or carriage return"
  for v in ALERT_WEBHOOK_URL ALERT_AUTH_TOKEN; do
    if [[ "${!v}" == *$'\n'* || "${!v}" == *$'\r'* ]]; then printf -v "$v" '%s' ""; fi
  done
fi

# Nothing to do, unless an interrupted switch is waiting to be resolved (checked again
# under the lock).
# shellcheck disable=SC2317 # also reached through the EXIT trap's callers
nothing_pending() {
  [[ "$DO_ROLLBACK" == 0 && ! -e "$JOURNAL" ]] || return 0
  if [[ "$DO_RESUME" == 1 ]]; then
    log "no interrupted switch; nothing to resume"
    exit 0
  fi
  if [[ "$AUTO_UPDATE" == "off" ]]; then
    log "AUTO_UPDATE=off; nothing to do"
    exit 0
  fi
}

# --- Helpers ------------------------------------------------------------------------
STAMP="$(date +%Y%m%d-%H%M%S)"
TMP_ITEMS=()
FLAG_SET=0
SWITCH_ACTIVE=0 # 1 while a switch is in progress and no deliberate exit was taken
PERMIT_OWNED=0  # 1 while START_FLAG is the permit this process wrote
HOLD_EXIT=0     # 1 when leaving deliberately with the switch journal kept (a hold)
URGENT_SENT=0   # 1 once this run has sent an urgent alert
# shellcheck disable=SC2317 # called from the EXIT trap
cleanup() {
  local rc=$?
  if [[ "$SWITCH_ACTIVE" == 1 ]]; then
    # Died in the middle of a switch. The journal stays; the next run resumes it.
    log "ERROR: auto-update stopped unexpectedly in the middle of a switch (exit ${rc}); the next run (or --rollback) resumes it"
    send "[${ALERT_NAME}] URGENT: auto-update stopped unexpectedly during a release switch; the app may be down and is not started again (not even by a crash restart) until the switch is resumed. The next run resumes it, or now: sudo ${OPS_BIN}/auto-update.sh --rollback. Check: systemctl status ${SERVICE}" \
      "Price checker update ABORTED" "rotating_light" "urgent" || true
  fi
  # (Defined further down: an exit before that point has no permit to handle.)
  if declare -F permit_on_exit >/dev/null; then permit_on_exit; fi
  # A failed boot-time resume (the resume unit) always calls a human, also when it failed
  # before any switch step (lock timeout, layout check, unreadable journal).
  if [[ "$DO_RESUME" == 1 && "$DRY_RUN" == 0 && "$rc" != 0 && "$URGENT_SENT" == 0 ]] && declare -F send >/dev/null; then
    local state="While ${JOURNAL} exists the app does not start and syncs stay paused; after fixing the cause: sudo ${OPS_BIN}/auto-update.sh --resume."
    [[ -e "$JOURNAL" ]] || state="The switch journal is gone (the interrupted update was rolled back or its outcome is final); check that ${SERVICE} runs the expected release."
    send "[${ALERT_NAME}] URGENT: auto-update --resume (finishing an interrupted release switch, e.g. at boot) exited with ${rc}. ${state} Check: journalctl -u ${RESUME_UNIT}. Log: $(log_tail 8)" \
      "Price checker update resume FAILED" "rotating_light" "urgent" || true
  fi
  if [[ "$FLAG_SET" == 1 ]]; then rm -f -- "$MAINTENANCE_FLAG"; fi
  local item
  for item in ${TMP_ITEMS[@]+"${TMP_ITEMS[@]}"}; do rm -rf -- "$item"; done
}
trap cleanup EXIT
nothing_pending

as_app() { runuser -u "$APP_USER" -- "$@"; }
# chown only as root (the non-root test mode cannot chown).
chown_root() { if [[ -z "$NON_ROOT_TEST" ]]; then chown "$@"; fi; }
# systemctl without the lock fd: nothing it starts may keep the deploy lock held.
svc() { systemctl "$@" 9>&-; }
APP_GROUP="$(id -gn "$APP_USER" 2>/dev/null || echo "$APP_USER")"

# Tests only: die like a crash (SIGKILL, no traps) at a named point.
crash_point() {
  if [[ -n "$NON_ROOT_TEST" && "${AUTO_UPDATE_TEST_CRASH_AT:-}" == "$1" ]]; then kill -9 "$$"; fi
  return 0
}

# Compare dotted versions (vX.Y.Z): ver_gt true when $1 > $2, ver_ge when $1 >= $2.
ver_gt() { [[ "$1" != "$2" && "$(printf '%s\n%s\n' "$1" "$2" | sort -V | tail -n 1)" == "$1" ]]; }
ver_ge() { [[ "$1" == "$2" ]] || ver_gt "$1" "$2"; }

release_of() { # basename of the release a link points to; empty when not a valid link
  local target
  target="$(readlink -- "$1" 2>/dev/null)" || return 0
  [[ -d "$1/" ]] || return 0
  basename -- "$target"
}

# Atomically point link $1 at releases/$2 (relative target, then rename over the link),
# then fsync the directory so the rename survives a power cut.
point_link() {
  local link="$1" tag="$2" tmp="$1.new-$$"
  ln -sfn -- "releases/$tag" "$tmp" && mv -Tf -- "$tmp" "$link" || return 1
  sync -- "$(dirname -- "$link")" || log "WARNING: could not fsync $(dirname -- "$link") after repointing $link"
  return 0
}

send() { # MESSAGE TITLE TAGS PRIORITY; never fatal
  local rc=0
  if [[ "${4:-}" == urgent ]]; then URGENT_SENT=1; fi
  notify_send "$@" || rc=$?
  case "$rc" in
    0) log "notification sent: $1" ;;
    2) log "ALERT_WEBHOOK_URL not set; not sending: $1" ;;
    *) log "WARNING: notification failed (HTTP ${NOTIFY_POST_CODE:-none}, curl exit ${NOTIFY_POST_RC})" ;;
  esac
  return 0
}

# Send a failure alert once per (tag, reason key); again only when either changes.
alert_once() { # KEY MESSAGE TITLE TAGS PRIORITY
  local sig="${TO:--}|$1"
  shift
  if [[ "$DRY_RUN" == 1 ]]; then return 0; fi
  if [[ "$(head -n 1 -- "$ALERTED_FILE" 2>/dev/null || true)" == "$sig" ]]; then
    log "already alerted for this failure ($sig); not alerting again"
    return 0
  fi
  send "$@"
  printf '%s\n' "$sig" >"$ALERTED_FILE" 2>/dev/null || log "WARNING: could not write $ALERTED_FILE"
  return 0
}
alert_reset() { if [[ "$DRY_RUN" == 0 ]]; then rm -f -- "$ALERTED_FILE" 2>/dev/null || true; fi; }

log_tail() { # last lines of this run's log, flattened, at most ~1500 characters
  [[ -n "$RUN_LOG" && -s "$RUN_LOG" ]] || return 0
  tail -n "${1:-12}" -- "$RUN_LOG" | cut -c 21- | tr '\n' '|' | sed 's/|$//; s/|/ | /g' | tail -c 1500
}

service_journal_tail() {
  command -v journalctl >/dev/null 2>&1 || return 0
  journalctl -u "$SERVICE" -n 15 --no-pager -o cat 2>/dev/null | tail -c 1200 | tr '\n' '|' | sed 's/|*$//; s/|/ | /g' || true
}

# Maintenance flag: health-alert.sh skips its checks while it is fresh.
set_flag() {
  [[ "$DRY_RUN" == 1 ]] && return 0
  mkdir -p -- "$(dirname -- "$MAINTENANCE_FLAG")"
  printf 'auto-update %s (pid %s, %s)\n' "$1" "$$" "$(date '+%F %T')" >"$MAINTENANCE_FLAG"
  FLAG_SET=1
}
clear_flag() {
  if [[ "$FLAG_SET" == 1 ]]; then rm -f -- "$MAINTENANCE_FLAG"; fi
  FLAG_SET=0
}
# Sync pause flag: while it exists and is under 30 minutes old, the app answers syncs
# with 503 + Retry-After and writes nothing. Set before the stop, kept fresh during
# the switch, removed once the update is committed or the rollback has finished.
sync_pause_set() {
  [[ "$DRY_RUN" == 1 ]] && return 0
  printf 'auto-update %s (pid %s, %s)\n' "$1" "$$" "$(date '+%F %T')" >"$SYNC_PAUSE_FILE.tmp" &&
    chmod 644 -- "$SYNC_PAUSE_FILE.tmp" && mv -f -- "$SYNC_PAUSE_FILE.tmp" "$SYNC_PAUSE_FILE"
}
sync_pause_clear() { rm -f -- "$SYNC_PAUSE_FILE" "$SYNC_PAUSE_FILE.tmp" 2>/dev/null || log "WARNING: could not remove $SYNC_PAUSE_FILE"; }
touch_flags() {
  if [[ "$FLAG_SET" == 1 ]]; then touch -- "$MAINTENANCE_FLAG" 2>/dev/null || true; fi
  if [[ -e "$SYNC_PAUSE_FILE" ]]; then touch -- "$SYNC_PAUSE_FILE" 2>/dev/null || true; fi
}

# --- Switch journal (shared/state/switch-in-progress) ---------------------------------
# One KEY=VALUE file, replaced atomically at every phase: written to a temporary file,
# fsynced, renamed over the journal, and the directory fsynced. Each phase is written
# before the step it names is taken, so the journal never claims less than happened:
#   update:  stopping stopped snapshotted switched started verified committed
#            rollback rb-stopped rb-switched rb-staged rb-aside rb-restored rb-started
#   manual:  stopping   (--rollback of a committed release, code only; resumed from the start)
# A phase that cannot be written stops the switch where it is (see the callers). The
# journal is removed only once the update is committed or the rollback has finished;
# while it exists the app keeps syncs paused.
J_KIND="" J_FROM="" J_TO="" J_SHA="" J_PRE_COPY="" J_PRE_SIZE="" J_PRE_SHA256="" J_PRE_SCHEMA=""
J_STAGED="" J_ASIDE="" J_PHASE="" J_REASON="" J_UPDATED=""
journal_write() { # PHASE: J_PHASE changes only when the phase is on disk
  local tmp="$JOURNAL.tmp-$$"
  if [[ -n "$NON_ROOT_TEST" && "${AUTO_UPDATE_TEST_JOURNAL_FAIL_AT:-}" == "$1" ]]; then
    log "WARNING: could not write the switch journal $JOURNAL (phase $1; test)"
    return 1
  fi
  if {
    printf 'KIND=%s\nFROM=%s\nTO=%s\nSHA=%s\nPRE_COPY=%s\nPRE_SIZE=%s\nPRE_SHA256=%s\nPRE_SCHEMA=%s\nSTAGED=%s\nASIDE=%s\nPHASE=%s\nREASON=%s\nPID=%s\nUPDATED=%s\n' \
      "$J_KIND" "$J_FROM" "$J_TO" "$J_SHA" "$J_PRE_COPY" "$J_PRE_SIZE" "$J_PRE_SHA256" "$J_PRE_SCHEMA" \
      "$J_STAGED" "$J_ASIDE" "$1" "$(printf '%s' "$J_REASON" | tr -d '\n\r' | cut -c 1-300)" "$$" \
      "$(date '+%F %T %z')" >"$tmp" &&
      chmod 600 -- "$tmp" && sync -- "$tmp" && mv -f -- "$tmp" "$JOURNAL" && sync -- "$SHARED_STATE"
  } 2>/dev/null; then
    J_PHASE="$1"
    crash_point "$1"
    return 0
  fi
  rm -f -- "$tmp" 2>/dev/null || true
  log "WARNING: could not write the switch journal $JOURNAL (phase $1)"
  return 1
}
journal_clear() {
  rm -f -- "$JOURNAL" 2>/dev/null || log "WARNING: could not remove $JOURNAL"
  permit_remove
}
phase_rank() {
  case "$1" in
    stopping) echo 1 ;; stopped) echo 2 ;; snapshotted) echo 3 ;; switched) echo 4 ;;
    started) echo 5 ;; verified) echo 6 ;; committed) echo 7 ;;
    rollback) echo 10 ;; rb-stopped) echo 11 ;; rb-switched) echo 12 ;; rb-staged) echo 13 ;;
    rb-aside) echo 14 ;; rb-restored) echo 15 ;; rb-started) echo 16 ;;
    *) echo 0 ;;
  esac
}
journal_read() { # parse and validate; returns 1 when the journal is unusable
  local KIND="" FROM="" TO="" SHA="" PRE_COPY="" PRE_SIZE="" PRE_SHA256="" PRE_SCHEMA="" STAGED="" ASIDE=""
  local PHASE="" REASON="" UPDATED=""
  parse_kv "$JOURNAL" 0 KIND FROM TO SHA PRE_COPY PRE_SIZE PRE_SHA256 PRE_SCHEMA STAGED ASIDE PHASE REASON UPDATED
  J_KIND="$KIND" J_FROM="$FROM" J_TO="$TO" J_SHA="$SHA" J_PRE_COPY="$PRE_COPY" J_PRE_SIZE="$PRE_SIZE"
  J_PRE_SHA256="$PRE_SHA256" J_PRE_SCHEMA="$PRE_SCHEMA" J_STAGED="$STAGED" J_ASIDE="$ASIDE"
  J_PHASE="$PHASE" J_REASON="$REASON" J_UPDATED="$UPDATED"
  [[ "$J_KIND" == update || "$J_KIND" == manual ]] || return 1
  [[ "$J_FROM" =~ $TAG_RE && "$J_TO" =~ $TAG_RE && "$J_FROM" != "$J_TO" ]] || return 1
  (($(phase_rank "$J_PHASE") > 0)) || return 1
  [[ -z "$J_SHA" || "$J_SHA" =~ ^[0-9a-f]{40}$ ]] || return 1
  [[ -z "$J_PRE_SIZE" || "$J_PRE_SIZE" =~ ^[0-9]+$ ]] || return 1
  [[ -z "$J_PRE_SHA256$J_PRE_SCHEMA" || ("$J_PRE_SHA256" =~ ^[0-9a-f]{64}$ && "$J_PRE_SCHEMA" =~ ^[0-9a-f]{64}$) ]] || return 1
  if [[ "$J_KIND" == update ]]; then
    [[ "$J_PRE_COPY" == "$PRE_DIR"/price-checker-*.db && "$J_PRE_COPY" != *..* ]] || return 1
    [[ -z "$J_STAGED" || ("$J_STAGED" == "$DATA_DIR"/.rollback-*.db && "$J_STAGED" != *..*) ]] || return 1
    [[ -z "$J_ASIDE" || ("$J_ASIDE" == "$DATA_DIR"/failed-update-* && "$J_ASIDE" != *..*) ]] || return 1
  elif [[ "$J_PHASE" != stopping ]]; then
    return 1
  fi
  return 0
}

# --- Health ---------------------------------------------------------------------------
# Health probe: sets PROBE_CODE, PROBE_STATUS, PROBE_VERSION and, from 1.3.0 on, the
# sync gate the answering process resolved (PROBE_GATE true|false, empty when not
# reported; PROBE_GATE_FLAG, PROBE_GATE_JOURNAL).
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
    PROBE_GATE="$(printf '%s' "$body" | jq -rs 'last | if type == "object" and (.syncGate | type) == "object" then (.syncGate.enabled | tostring) else empty end' 2>/dev/null | head -n 1 || true)"
    PROBE_GATE_FLAG="$(printf '%s' "$body" | jq -rs 'last | if type == "object" and (.syncGate | type) == "object" then (.syncGate.flag // "" | tostring) else empty end' 2>/dev/null | head -n 1 || true)"
    PROBE_GATE_JOURNAL="$(printf '%s' "$body" | jq -rs 'last | if type == "object" and (.syncGate | type) == "object" then (.syncGate.journal // "" | tostring) else empty end' 2>/dev/null | head -n 1 || true)"
  else
    PROBE_STATUS="$(printf '%s' "$body" | sed -n 's/^[^"]*"status"[[:space:]]*:[[:space:]]*"\([a-z]*\)".*/\1/p' | head -n 1)"
    PROBE_VERSION="$(printf '%s' "$body" | sed -n 's/.*"version"[[:space:]]*:[[:space:]]*"\([0-9A-Za-z.+-]*\)".*/\1/p' | head -n 1)"
    local gate
    gate="$(printf '%s' "$body" | sed -n 's/.*"syncGate"[[:space:]]*:[[:space:]]*{\([^}]*\)}.*/\1/p' | head -n 1)"
    PROBE_GATE="$(printf '%s' "$gate" | sed -n 's/.*"enabled"[[:space:]]*:[[:space:]]*\(true\|false\).*/\1/p')"
    PROBE_GATE_FLAG="$(printf '%s' "$gate" | sed -n 's/.*"flag"[[:space:]]*:[[:space:]]*"\([^"]*\)".*/\1/p')"
    PROBE_GATE_JOURNAL="$(printf '%s' "$gate" | sed -n 's/.*"journal"[[:space:]]*:[[:space:]]*"\([^"]*\)".*/\1/p')"
  fi
}
# The answering app pauses syncs on our flag and journal. GATE_REASON says why not.
gate_matches() {
  GATE_REASON=""
  if [[ -z "$PROBE_GATE" ]]; then
    GATE_REASON="${HEALTH_URL} reports no sync gate (syncGate)"
  elif [[ "$PROBE_GATE" != true ]]; then
    GATE_REASON="the app's sync gate is off (SYNC_PAUSE_FILE is not set in its environment)"
  elif [[ "$PROBE_GATE_FLAG" != "$SYNC_PAUSE_FILE" || "$PROBE_GATE_JOURNAL" != "$JOURNAL" ]]; then
    GATE_REASON="the app's sync gate watches flag '${PROBE_GATE_FLAG}' and journal '${PROBE_GATE_JOURNAL}', not ${SYNC_PAUSE_FILE} and ${JOURNAL}"
  fi
  [[ -z "$GATE_REASON" ]]
}
probe_healthy() { [[ "$PROBE_CODE" == "200" && "$PROBE_STATUS" =~ ^(ok|degraded)$ ]]; }
probe_desc() { echo "HTTP ${PROBE_CODE}, status ${PROBE_STATUS:-none}${PROBE_VERSION:+, version ${PROBE_VERSION}}"; }

# The answer must come from release $1: same version, and a version is required from
# FIRST_VERSIONED_TAG on (an older release, e.g. a rollback target, may report none).
version_matches() {
  local tag="$1"
  if [[ -z "$PROBE_VERSION" ]]; then
    if ver_ge "$tag" "$FIRST_VERSIONED_TAG"; then
      VERIFY_REASON="health answered without a version; ${tag} must report ${tag#v}"
      return 1
    fi
    return 0
  fi
  if [[ "$PROBE_VERSION" != "${tag#v}" ]]; then
    VERIFY_REASON="health answered for version ${PROBE_VERSION}, expected ${tag#v}"
    return 1
  fi
}

# Verify release $1: a healthy answer within VERIFY_TIMEOUT, then VERIFY_PROBES healthy
# answers in a row, VERIFY_PROBE_INTERVAL apart (a crash loop fails it). With $2 = gate
# (the release an update switches to, from 1.3.0 on) every answer must also report the
# sync gate on our flag and journal. VERIFY_REASON says why on failure.
verify_release() {
  local tag="$1" gate=0 deadline n
  if [[ "${2:-}" == gate ]] && ver_ge "$tag" "$FIRST_VERSIONED_TAG"; then gate=1; fi
  deadline=$((SECONDS + VERIFY_TIMEOUT))
  VERIFY_REASON=""
  while :; do
    touch_flags
    probe
    if probe_healthy; then
      version_matches "$tag" || return 1
      if ((gate)) && ! gate_matches; then
        VERIFY_REASON="$GATE_REASON: syncs are not paused"
        return 1
      fi
      break
    fi
    if ((SECONDS >= deadline)); then
      VERIFY_REASON="no healthy answer within ${VERIFY_TIMEOUT}s (last: $(probe_desc))"
      return 1
    fi
    sleep "$VERIFY_INTERVAL"
  done
  n=1
  log "health: probe $n/$VERIFY_PROBES: $(probe_desc)"
  while ((n < VERIFY_PROBES)); do
    sleep "$VERIFY_PROBE_INTERVAL"
    touch_flags
    probe
    n=$((n + 1))
    if ! probe_healthy; then
      VERIFY_REASON="health probe $n/$VERIFY_PROBES failed after a healthy answer ($(probe_desc)): not staying up"
      return 1
    fi
    version_matches "$tag" || return 1
    if ((gate)) && ! gate_matches; then
      VERIFY_REASON="$GATE_REASON: syncs are not paused"
      return 1
    fi
    log "health: probe $n/$VERIFY_PROBES: $(probe_desc)"
  done
  return 0
}

# --- Start permit (UPDATER_START_FLAG, /run/price-checker/updater-start) ---------------
# While the switch journal exists, the app unit's ExecCondition= (run as root) lets a
# start through only when:
#   (a) there is no journal; or
#   (b) the permit names a live process, by PID and start time (field 22 of
#       /proc/PID/stat), that is auto-update.sh: the run holding the deploy lock, which
#       wrote it; or
#   (c) the permit is a hold permit (HELD_JOURNAL_SHA256) and the journal's sha256 is
#       still that value: the updater stopped deliberately and left the app running.
# Anything else, including an unreadable shared/state, skips the start. Only the run
# holding the lock writes the permit: before its starts (start_app), and when it resumes
# a journal (it takes over a permit left by a hold). It stays while that run owns the
# switch, so the unit's Restart= works during verification; stop_service and
# journal_clear remove it, and so does the exit, unless the run leaves a hold with the
# app running: then it becomes a hold permit for that exact journal state. A run that
# dies unexpectedly leaves a permit whose process is gone: nothing starts the app (not a
# crash restart, not a boot) until a run resolves the journal. /run is empty after a
# reboot. Dry runs and runs waiting for the lock never write or remove it.
proc_start() { # PID: start time after boot in clock ticks (field 22 of /proc/PID/stat)
  local st
  st="$(cat -- "/proc/$1/stat" 2>/dev/null)" || return 1
  printf '%s\n' "${st##*) }" | cut -d ' ' -f 20
}
permit_write() {
  local tmp="$START_FLAG.tmp-$$" st
  st="$(proc_start "$$")" || st=""
  if { mkdir -p -- "$(dirname -- "$START_FLAG")" &&
    printf 'PID=%s\nSTART=%s\nTO=%s\nPHASE=%s\nWRITTEN=%s\n' "$$" "$st" "$J_TO" "$J_PHASE" "$(date '+%F %T %z')" >"$tmp" &&
    chmod 644 -- "$tmp" && mv -f -- "$tmp" "$START_FLAG"; } 2>/dev/null; then
    PERMIT_OWNED=1
    return 0
  fi
  rm -f -- "$tmp" 2>/dev/null || true
  log "WARNING: could not write the start permit $START_FLAG"
  return 1
}
permit_mine() { [[ "$PERMIT_OWNED" == 1 && "$(sed -n 's/^PID=//p' -- "$START_FLAG" 2>/dev/null)" == "$$" ]]; }
permit_remove() { # only the permit this process wrote
  if permit_mine; then rm -f -- "$START_FLAG" 2>/dev/null || log "WARNING: could not remove $START_FLAG"; fi
  PERMIT_OWNED=0
}
app_running() { [[ "$(svc is-active "$SERVICE" 2>/dev/null)" =~ ^(active|activating|reloading)$ ]]; }
# shellcheck disable=SC2317 # called from the EXIT trap
permit_on_exit() {
  permit_mine || return 0
  if [[ "$HOLD_EXIT" == 1 && -e "$JOURNAL" ]] && app_running; then
    local h tmp="$START_FLAG.tmp-$$"
    h="$(sha256sum -- "$JOURNAL" 2>/dev/null | cut -c 1-64)"
    if [[ "$h" =~ ^[0-9a-f]{64}$ ]] && {
      printf 'PID=\nSTART=\nTO=%s\nPHASE=%s\nHELD_JOURNAL_SHA256=%s\nWRITTEN=%s\n' "$J_TO" "$J_PHASE" "$h" "$(date '+%F %T %z')" >"$tmp" &&
        chmod 644 -- "$tmp" && mv -f -- "$tmp" "$START_FLAG"
    } 2>/dev/null; then
      log "held with $SERVICE running: $START_FLAG lets the unit restart it after a crash while the journal stays as it is"
      return 0
    fi
    rm -f -- "$tmp" 2>/dev/null || true
  fi
  permit_remove
}
# What a hold means for the app, for the alerts.
hold_app_note() {
  if app_running; then
    echo "${SERVICE} is left running; systemd restarts it after a crash while the journal stays as it is, but not after a reboot (it then stays down until --resume)"
  else
    echo "${SERVICE} is left stopped; nothing starts it (not a manual start, not a reboot) until --resume"
  fi
}

# Stop the service and confirm it is no longer active. The permit goes first.
stop_service() {
  permit_remove
  svc stop "$SERVICE" || return 1
  if svc is-active --quiet "$SERVICE"; then return 1; fi
  return 0
}
# Start the service with this run's permit (see above). A start the unit's ExecCondition=
# skipped also returns 0: the unit must be active (or restarting) afterwards, or the start
# failed. Health is judged by the verification that follows.
start_app() {
  permit_write || log "WARNING: the unit's ExecCondition= may skip this start"
  svc start "$SERVICE" || return 1
  if ! app_running; then
    log "ERROR: $SERVICE is not active after systemctl start (skipped by its ExecCondition=, or it failed at once)"
    return 1
  fi
  return 0
}

# Bookkeeping in STATE_DIR is never fatal: a full /var must not stop a rollback.
failed_tag_add() {
  [[ "$DRY_RUN" == 1 ]] && return 0
  if grep -qxF -- "$1" "$FAILED_TAGS_FILE" 2>/dev/null; then return 0; fi
  if ! { printf '%s\n' "$1" >>"$FAILED_TAGS_FILE"; } 2>/dev/null; then
    log "WARNING: could not record $1 in $FAILED_TAGS_FILE (disk full?); a later run may try it again"
  fi
  return 0
}
failed_tag_remove() {
  [[ "$DRY_RUN" == 1 ]] && return 0
  grep -qxF -- "$1" "$FAILED_TAGS_FILE" 2>/dev/null || return 0
  local rest tmp="$FAILED_TAGS_FILE.new"
  rest="$(grep -vxF -- "$1" "$FAILED_TAGS_FILE" 2>/dev/null || true)"
  if { printf '%s' "${rest:+$rest$'\n'}" >"$tmp" && mv -f -- "$tmp" "$FAILED_TAGS_FILE"; } 2>/dev/null; then
    return 0
  fi
  rm -f -- "$tmp" 2>/dev/null || true
  log "WARNING: could not remove $1 from $FAILED_TAGS_FILE; remove that line by hand"
  return 0
}
is_failed_tag() { grep -qxF -- "$1" "$FAILED_TAGS_FILE" 2>/dev/null; }

db_files_present() { # any of the live database files
  local f
  for f in "$DB" "$DB-wal" "$DB-shm"; do
    if as_app test -e "$f" || as_app test -L "$f"; then return 0; fi
  done
  return 1
}
# Read-only checks, as the app user. A missing or empty file never passes: sqlite3 would
# create or accept an empty database and call it "ok".
quick_check() { # $1 database file; prints "ok" or what is wrong
  if ! as_app test -f "$1" || ! as_app test -s "$1"; then
    echo "missing or empty: $1"
    return 0
  fi
  as_app sqlite3 -readonly "$1" "PRAGMA quick_check;" 2>&1 || true
}
schema_sig() { # $1 database file; sha256 of its schema, empty when it has none
  local s
  s="$(as_app sqlite3 -readonly "$1" "SELECT type, name, tbl_name, sql FROM sqlite_master ORDER BY type, name;" 2>/dev/null)" || return 0
  [[ -n "$s" ]] && printf '%s' "$s" | sha256sum | cut -c 1-64
  return 0
}
file_sha256() { as_app sha256sum -- "$1" 2>/dev/null | cut -c 1-64; }
# The live database is the restored pre-update copy: present, non-empty, passes a
# read-only quick_check, has the copy's schema and, while no app has opened it since
# ($1 = 1), the copy's exact size and sha256. Sets RESTORED_REASON when not.
db_is_restored() {
  local check
  RESTORED_REASON=""
  check="$(quick_check "$DB")"
  if [[ "$check" != ok ]]; then
    RESTORED_REASON="quick_check: $(printf '%s' "$check" | head -n 2)"
  elif [[ -z "$J_PRE_SCHEMA" || "$(schema_sig "$DB")" != "$J_PRE_SCHEMA" ]]; then
    RESTORED_REASON="its schema is not the pre-update copy's"
  elif [[ "$1" == 1 ]] && [[ "$(as_app stat -c %s -- "$DB")" != "$J_PRE_SIZE" || "$(file_sha256 "$DB")" != "$J_PRE_SHA256" ]]; then
    RESTORED_REASON="its size or sha256 is not the pre-update copy's"
  fi
  [[ -z "$RESTORED_REASON" ]]
}

# --- Pruning and ops scripts -----------------------------------------------------------
prune_releases() {
  local -a tags=() keep=()
  local d t cur prev
  cur="$(release_of "$CURRENT_LINK")"
  prev="$(release_of "$PREVIOUS_LINK")"
  for d in "$RELEASES"/*/; do
    t="$(basename -- "$d")"
    [[ "$t" =~ $TAG_RE ]] && tags+=("$t")
  done
  ((${#tags[@]})) || return 0
  [[ -n "$cur" ]] && keep+=("$cur")
  [[ -n "$prev" && "$prev" != "$cur" ]] && keep+=("$prev")
  while IFS= read -r t; do # newest first
    ((${#keep[@]} < KEEP_RELEASES)) || break
    [[ " ${keep[*]} " == *" $t "* ]] || keep+=("$t")
  done < <(printf '%s\n' "${tags[@]}" | sort -rV)
  for t in "${tags[@]}"; do
    [[ " ${keep[*]} " == *" $t "* ]] && continue
    [[ "$t" == "$cur" || "$t" == "$prev" ]] && continue # belt and braces
    log "pruning release $t"
    rm -rf -- "${RELEASES:?}/$t"
  done
  log "releases kept (${#keep[@]}): ${keep[*]}"
}
# Newest KEEP_DB_BACKUPS pre-update copies; never the last one, never one a pending
# switch journal refers to.
prune_db_copies() {
  local -a files=()
  local f i excess
  while IFS= read -r f; do files+=("$f"); done < <(as_app find "$PRE_DIR" -maxdepth 1 -type f -name 'price-checker-*.db' | sort)
  excess=$((${#files[@]} - KEEP_DB_BACKUPS))
  for ((i = 0; i < excess && i < ${#files[@]} - 1; i++)); do
    [[ -e "$JOURNAL" && "${files[$i]}" == "$J_PRE_COPY" ]] && continue
    log "pruning pre-update copy ${files[$i]}"
    as_app rm -f -- "${files[$i]}"
  done
}
# Newest KEEP_FAILED_DB failed-update-* directories (database files of rolled-back
# updates); the newest is always kept.
prune_failed_dirs() {
  local -a dirs=()
  local d i excess
  while IFS= read -r d; do dirs+=("$d"); done < <(as_app find "$DATA_DIR" -mindepth 1 -maxdepth 1 -type d -name 'failed-update-*' | sort)
  excess=$((${#dirs[@]} - KEEP_FAILED_DB))
  for ((i = 0; i < excess && i < ${#dirs[@]} - 1; i++)); do
    [[ -e "$JOURNAL" && "${dirs[$i]}" == "$J_ASIDE" ]] && continue
    log "pruning ${dirs[$i]}"
    as_app rm -rf -- "${dirs[$i]}"
  done
}
# Root-owned copies of the ops scripts, from the commit the release was built from.
install_ops_scripts() { # $1 commit
  [[ -d "$OPS_BIN" && "$1" =~ ^[0-9a-f]{40}$ ]] || return 0
  local f dest tmp
  mkdir -p -- "$OPS_BIN/lib"
  for f in auto-update.sh health-alert.sh backup-db.sh lib/notify.sh; do
    dest="$OPS_BIN/$f"
    tmp="$dest.new-$$"
    if ! git --git-dir="$MIRROR" show "$1:scripts/$f" >"$tmp" 2>/dev/null || ! bash -n "$tmp"; then
      rm -f -- "$tmp"
      log "WARNING: could not install scripts/$f from ${1:0:12} into $OPS_BIN; keeping the old copy"
      continue
    fi
    if cmp -s -- "$tmp" "$dest"; then
      rm -f -- "$tmp"
      continue
    fi
    chmod 755 -- "$tmp"
    mv -f -- "$tmp" "$dest"
    log "installed scripts/$f from ${1:0:12} into $OPS_BIN"
  done
}
housekeeping() {
  prune_releases || log "WARNING: pruning releases failed"
  prune_db_copies || log "WARNING: pruning pre-update copies failed"
  prune_failed_dirs || log "WARNING: pruning failed-update directories failed"
  find "$STATE_DIR/logs" -maxdepth 1 -type f -name 'run-*.log' 2>/dev/null | sort | head -n -30 | xargs -r rm -f -- || true
}

# --- Switch steps ------------------------------------------------------------------------
# FROM, TO, PRE_COPY, SHA are set by the caller (fresh update or a resumed journal).
FROM="" TO="" PRE_COPY="" SHA=""
UPDATE_RESULT=""
RESUMING=0

finish_exit() { # $1 exit code: leave the switch deliberately
  SWITCH_ACTIVE=0
  if [[ -e "$JOURNAL" ]]; then HOLD_EXIT=1; fi
  exit "$1"
}

# A phase after the switch could not be journalled: leave everything as it is (the
# journal still names the last phase that is true, and syncs stay paused while it
# exists) and call a human. The next run, or --resume, picks it up from there.
hold_switch() { # REASON
  log "ERROR: $1; leaving the switch where it is"
  clear_flag
  send "[${ALERT_NAME}] URGENT: update ${FROM} → ${TO} stopped half way: $1. current -> $(release_of "$CURRENT_LINK"); $(hold_app_note). Syncs stay paused while ${JOURNAL} exists. Fix the cause (disk full?), then run: sudo ${OPS_BIN}/auto-update.sh --resume. Log: $(log_tail 8)" \
    "Price checker update on hold" "rotating_light" "urgent"
  finish_exit 2
}

# A phase could not be journalled. Before the switch (a fresh run, current still on
# FROM) the switch is aborted. Once current is on TO, or while resuming, it is held:
# nothing is undone on the strength of a journal that may not say what happened.
phase_write_failed() { # PHASE
  if [[ "$RESUMING" == 1 || "$(release_of "$CURRENT_LINK")" == "$TO" ]]; then
    hold_switch "could not write the switch journal (phase $1)"
  fi
  abort_before_switch "could not write the switch journal (phase $1)"
}

# TO never ran (the journal never got to `started`): back on FROM with the database
# untouched. The pre-update copy is deleted only by the run that made it; a resumed run
# leaves it to pruning. Never once current is on TO: that is held instead.
abort_before_switch() {
  if [[ "$(release_of "$CURRENT_LINK")" == "$TO" ]]; then
    hold_switch "$1 (current already points at $TO)"
  fi
  log "ERROR: $1"
  if [[ "$RESUMING" == 0 ]]; then
    as_app rm -f -- "$PRE_COPY" "$PRE_COPY-journal" "$PRE_COPY-wal" "$PRE_COPY-shm" 2>/dev/null || true
  fi
  local note="restarted on ${FROM}" rc=1
  stop_service || log "WARNING: could not stop $SERVICE"
  if ! point_link "$CURRENT_LINK" "$FROM"; then
    note="could NOT point current back at ${FROM}"
    rc=2
  else
    start_app || true
    if ! verify_release "$FROM"; then
      note="restarted on ${FROM} but NOT healthy: ${VERIFY_REASON}"
      rc=2
    fi
  fi
  sync_pause_clear
  journal_clear
  clear_flag
  if ((rc == 2)); then
    send "[${ALERT_NAME}] URGENT: update to ${TO} aborted: $1 (${note}). Needs a human. Log: $(log_tail 8)" \
      "Price checker update aborted" "rotating_light" "urgent"
  else
    send "[${ALERT_NAME}] Update to ${TO} aborted: $1 (${note}). Log: $(log_tail 8)" \
      "Price checker update aborted" "warning" "high"
  fi
  finish_exit "$rc"
}

# VACUUM INTO the pre-update copy, quick_check and fsync it, and record its size, sha256
# and schema (a rollback checks the restored database against them).
snapshot_db() {
  local sq="'" check
  as_app rm -f -- "$PRE_COPY" "$PRE_COPY-journal" || return 1
  as_app sqlite3 -cmd ".timeout 30000" "$DB" "VACUUM INTO '${PRE_COPY//$sq/$sq$sq}'" || {
    SNAPSHOT_REASON="pre-update database copy (VACUUM INTO) failed"
    return 1
  }
  as_app sqlite3 "$PRE_COPY" "PRAGMA journal_mode=DELETE;" >/dev/null || {
    SNAPSHOT_REASON="could not set the journal mode of the pre-update copy"
    return 1
  }
  check="$(quick_check "$PRE_COPY")"
  [[ "$check" == "ok" ]] || {
    SNAPSHOT_REASON="quick_check on the pre-update copy: $(printf '%s' "$check" | head -n 3)"
    return 1
  }
  J_PRE_SIZE="$(as_app stat -c %s -- "$PRE_COPY")"
  J_PRE_SHA256="$(file_sha256 "$PRE_COPY")"
  J_PRE_SCHEMA="$(schema_sig "$PRE_COPY")"
  [[ -n "$J_PRE_SIZE" && -n "$J_PRE_SHA256" && -n "$J_PRE_SCHEMA" ]] || {
    SNAPSHOT_REASON="could not fingerprint the pre-update copy (empty schema?)"
    return 1
  }
  as_app sync -- "$PRE_COPY" "$PRE_DIR" || {
    SNAPSHOT_REASON="could not fsync the pre-update copy"
    return 1
  }
}

update_switch() { # fresh update: everything built and checked
  J_KIND=update J_FROM="$FROM" J_TO="$TO" J_SHA="$SHA" J_PRE_COPY="$PRE_COPY" J_PRE_SIZE="" J_PRE_SHA256=""
  J_PRE_SCHEMA="" J_STAGED="" J_ASIDE="" J_REASON=""
  set_flag "$FROM -> $TO"
  sync_pause_set "$FROM -> $TO" || {
    clear_flag
    die "could not write the sync pause flag $SYNC_PAUSE_FILE; not starting the switch"
  }
  if ! journal_write stopping; then
    sync_pause_clear
    clear_flag
    die "could not write the switch journal $JOURNAL; not starting the switch"
  fi
  SWITCH_ACTIVE=1
  log "stopping $SERVICE"
  stop_service || abort_before_switch "could not stop $SERVICE"
  journal_write stopped || phase_write_failed stopped
  log "copying the database to $PRE_COPY"
  touch_flags
  SNAPSHOT_REASON=""
  snapshot_db || abort_before_switch "${SNAPSHOT_REASON:-pre-update database copy failed}"
  journal_write snapshotted || phase_write_failed snapshotted
  touch_flags
  # Journalled before the link moves: a crash in between is finished forwards.
  journal_write switched || phase_write_failed switched
  log "switching current: $FROM -> $TO"
  point_link "$CURRENT_LINK" "$TO" || abort_before_switch "could not repoint $CURRENT_LINK"
  crash_point linked
  start_and_verify
}

start_and_verify() { # current is on TO, the service is stopped
  if (($(phase_rank "$J_PHASE") < $(phase_rank started))); then
    journal_write started || phase_write_failed started
  fi
  log "starting $SERVICE on $TO (migrations run on first start)"
  START_OK=1
  start_app || START_OK=0
  verify_and_finish
}

verify_and_finish() {
  if ((START_OK)) && verify_release "$TO" gate; then
    journal_write verified || hold_switch "could not write the switch journal (phase verified)"
    commit_update
  else
    ((START_OK)) || VERIFY_REASON="systemctl start $SERVICE failed"
    log "ERROR: $TO failed verification: $VERIFY_REASON"
    local jt
    jt="$(service_journal_tail)"
    [[ -n "$jt" ]] && log "service log: $jt"
    J_REASON="$VERIFY_REASON"
    rollback_update
  fi
}

# `committed` is on disk before syncs resume: from there on recovery only goes forward,
# so nothing a sync writes is ever rolled back.
commit_update() {
  if [[ "$J_PHASE" != committed ]]; then
    # The release tree and the rename of `current` reach the disk before the commit does.
    { sync -f -- "$RELEASES/$TO/" && sync -- "$APP_BASE"; } 2>/dev/null ||
      hold_switch "could not flush $RELEASES/$TO and $CURRENT_LINK to disk before the commit"
    journal_write committed || hold_switch "could not write the switch journal (phase committed)"
  fi
  point_link "$PREVIOUS_LINK" "$FROM" || log "WARNING: could not repoint $PREVIOUS_LINK"
  failed_tag_remove "$TO"
  sync_pause_clear
  crash_point unpaused
  journal_clear
  clear_flag
  SWITCH_ACTIVE=0
  alert_reset
  log "updated $FROM -> $TO"
  send "[${ALERT_NAME}] Updated ${FROM} → ${TO}" "Price checker updated" "arrow_up" "default"
  rm -f -- "$NOTIFIED_FILE" 2>/dev/null || true
  UPDATE_RESULT=ok
}

rollback_fail() {
  log "ERROR: rollback failed: $1"
  local db_note="the database was restored"
  if (($(phase_rank "$J_PHASE") < $(phase_rank rb-restored))); then
    db_note="the database was NOT restored (live files untouched or moved to ${J_ASIDE:-?})"
  fi
  clear_flag # let health-alert.sh report the outage from now on
  send "[${ALERT_NAME}] URGENT: update to ${TO} failed (${J_REASON}) and the rollback to ${FROM} failed: $1; ${db_note}; $(hold_app_note). The journal ${JOURNAL} is kept (syncs stay paused): fix the cause, then run: sudo ${OPS_BIN}/auto-update.sh --rollback (resumes the rollback). Log: $(log_tail 10)" \
    "Price checker rollback FAILED" "rotating_light" "urgent"
  finish_exit 2
}

# Restore the pre-update copy, resumable at every step. The copy is staged next to the
# database (same filesystem), checked and fsynced before any live file is moved; the
# switch itself is a rename. A database that looks restored is checked, never assumed,
# and a staged copy left by an earlier run is checked again before it is used.
restore_db() {
  local entry check f strict=0 restage=0
  entry="$(phase_rank "$J_PHASE")"
  if ((entry >= $(phase_rank rb-restored))) || { ((entry >= $(phase_rank rb-staged))) && ! as_app test -e "$J_STAGED"; }; then
    # Restored before the interruption (the staged copy is gone once renamed). Byte for
    # byte the copy while no app has opened it, i.e. before rb-started.
    ((entry >= $(phase_rank rb-started))) || strict=1
    if db_is_restored "$strict"; then
      log "database already restored (checked$( ((strict)) && echo ', byte for byte'))"
      # The run that restored it may have died before its fsync completed (or the fsync
      # failed): flushed again before any phase moves on or the app starts.
      restored_db_sync || return 1
      return 0
    fi
    log "WARNING: $DB is not the restored pre-update copy ($RESTORED_REASON); restoring it again"
    entry=0
  fi
  if ((entry >= $(phase_rank rb-staged))); then
    check="$(quick_check "$J_STAGED")"
    if [[ "$check" == ok && "$(file_sha256 "$J_STAGED")" != "$J_PRE_SHA256" ]]; then
      check="sha256 differs from the one recorded at the snapshot"
    fi
    if [[ "$check" != ok ]]; then
      log "WARNING: the staged copy $J_STAGED failed its check ($(printf '%s' "$check" | head -n 2)); staging it again from $PRE_COPY"
      restage=1
    fi
  fi
  if ((entry < $(phase_rank rb-staged) || restage)); then
    as_app test -f "$PRE_COPY" || {
      RESTORE_REASON="pre-update copy $PRE_COPY is missing"
      return 1
    }
    as_app rm -f -- "$J_STAGED" "$J_STAGED.part" || true
    log "staging $PRE_COPY as $J_STAGED"
    if ! as_app cp -- "$PRE_COPY" "$J_STAGED.part"; then
      as_app rm -f -- "$J_STAGED.part" || true
      RESTORE_REASON="could not stage the pre-update copy in $DATA_DIR (disk full?); live database files untouched"
      return 1
    fi
    check="$(quick_check "$J_STAGED.part")"
    if [[ "$check" == ok && "$(file_sha256 "$J_STAGED.part")" != "$J_PRE_SHA256" ]]; then
      check="sha256 differs from the one recorded at the snapshot ($PRE_COPY is damaged)"
    fi
    if [[ "$check" != "ok" ]]; then
      as_app rm -f -- "$J_STAGED.part" || true
      RESTORE_REASON="the staged copy failed its check ($(printf '%s' "$check" | head -n 2)); live database files untouched"
      return 1
    fi
    if ! as_app sync -- "$J_STAGED.part" || ! as_app mv -f -- "$J_STAGED.part" "$J_STAGED" || ! as_app sync -- "$DATA_DIR"; then
      RESTORE_REASON="could not fsync and rename the staged copy; live database files untouched"
      return 1
    fi
    if (($(phase_rank "$J_PHASE") < $(phase_rank rb-staged))); then
      journal_write rb-staged || {
        RESTORE_REASON="could not write the switch journal (phase rb-staged); live database files untouched"
        return 1
      }
    fi
  fi
  as_app mkdir -p -m 700 -- "$J_ASIDE" || {
    RESTORE_REASON="could not create $J_ASIDE"
    return 1
  }
  if (($(phase_rank "$J_PHASE") < $(phase_rank rb-aside))); then
    journal_write rb-aside || {
      RESTORE_REASON="could not write the switch journal (phase rb-aside); live database files untouched"
      return 1
    }
  fi
  # Sidecars first, the database last: while the database is in place its -wal/-shm may
  # be too, and once it is gone they are gone as well, so a resumed run never finds a
  # stray -wal that SQLite could apply to the restored copy.
  for f in "$DB-wal" "$DB-shm" "$DB"; do
    if as_app test -e "$f" || as_app test -L "$f"; then
      as_app mv --backup=numbered -- "$f" "$J_ASIDE/" || {
        RESTORE_REASON="could not move $f aside"
        return 1
      }
      crash_point rb-aside-partial
    fi
  done
  if db_files_present; then
    RESTORE_REASON="database files are still in $DATA_DIR after moving them aside"
    return 1
  fi
  log "moved the failed database files to $J_ASIDE"
  as_app mv -- "$J_STAGED" "$DB" || {
    RESTORE_REASON="could not rename $J_STAGED to $DB"
    return 1
  }
  as_app chmod 600 -- "$DB" || true
  restored_db_sync || return 1
  log "restored the database from $PRE_COPY"
  return 0
}
# The restored database and both directories the restore changed (the data directory:
# the rename into place; the aside directory: the failed files moved in) reach the disk.
# A failure holds the rollback (app left stopped); a rerun flushes again.
restored_db_sync() {
  local -a paths=("$DB" "$DATA_DIR")
  if as_app test -d "$J_ASIDE"; then paths+=("$J_ASIDE"); fi
  as_app sync -- "${paths[@]}" || {
    RESTORE_REASON="could not fsync the restored database and its directories (${paths[*]})"
    return 1
  }
}

rollback_update() { # roll TO back to FROM; resumable from any rollback phase
  if (($(phase_rank "$J_PHASE") < $(phase_rank rollback))); then
    J_STAGED="$DATA_DIR/.rollback-$STAMP.db"
    J_ASIDE="$DATA_DIR/failed-update-$STAMP-$TO"
    if ! journal_write rollback; then
      J_STAGED="" J_ASIDE=""
      rollback_fail "could not write the switch journal (phase rollback); nothing was rolled back, current -> $(release_of "$CURRENT_LINK")"
    fi
  fi
  log "rolling back to $FROM"
  touch_flags
  stop_service || rollback_fail "could not stop $SERVICE"
  if (($(phase_rank "$J_PHASE") < $(phase_rank rb-stopped))); then
    journal_write rb-stopped || rollback_fail "could not write the switch journal (phase rb-stopped; app left stopped)"
  fi
  point_link "$CURRENT_LINK" "$FROM" || rollback_fail "could not repoint $CURRENT_LINK to $FROM"
  if (($(phase_rank "$J_PHASE") < $(phase_rank rb-switched))); then
    journal_write rb-switched || rollback_fail "could not write the switch journal (phase rb-switched; app left stopped)"
  fi
  RESTORE_REASON=""
  restore_db || rollback_fail "${RESTORE_REASON:-database restore failed} (app left stopped)"
  if (($(phase_rank "$J_PHASE") < $(phase_rank rb-restored))); then
    journal_write rb-restored || rollback_fail "could not write the switch journal (phase rb-restored; app left stopped)"
  fi
  # Journalled before the start: from rb-started on, FROM may have opened the database.
  if (($(phase_rank "$J_PHASE") < $(phase_rank rb-started))); then
    journal_write rb-started || rollback_fail "could not write the switch journal (phase rb-started; app left stopped)"
  fi
  start_app || rollback_fail "systemctl start $SERVICE failed on $FROM"
  verify_release "$FROM" || rollback_fail "$FROM is not healthy either: $VERIFY_REASON"
  # Recovered. Bookkeeping now, and never fatal.
  failed_tag_add "$TO"
  sync_pause_clear
  journal_clear
  clear_flag
  SWITCH_ACTIVE=0
  log "rolled back to $FROM"
  send "[${ALERT_NAME}] Update to ${TO} failed health check, rolled back to ${FROM}: ${J_REASON}. ${TO} is skipped until a newer tag or --retry-failed. Syncs were paused (503) during the update; Celigo retries them. Failed database files: ${J_ASIDE}. Log: $(log_tail 10)" \
    "Price checker update rolled back" "warning" "high"
  UPDATE_RESULT=rolledback
}

# Code only (--rollback of a committed release): FROM is the release being abandoned, TO
# the target; the database is kept. Every step can be redone, so an interrupted one starts
# over.
manual_rollback_finish() {
  local how="by hand"
  if ! stop_service; then
    sync_pause_clear
    journal_clear
    clear_flag
    send "[${ALERT_NAME}] URGENT: rollback ${FROM} → ${TO}: could not stop ${SERVICE} (current -> $(release_of "$CURRENT_LINK")). Needs a human." \
      "Price checker rollback FAILED" "rotating_light" "urgent"
    log "ERROR: could not stop $SERVICE; current -> $(release_of "$CURRENT_LINK")"
    finish_exit 2
  fi
  crash_point stopped
  if ! point_link "$CURRENT_LINK" "$TO"; then
    start_app || true
    sync_pause_clear
    journal_clear
    clear_flag
    send "[${ALERT_NAME}] URGENT: rollback ${FROM} → ${TO}: could not repoint ${CURRENT_LINK}; restarted on $(release_of "$CURRENT_LINK"). Needs a human." \
      "Price checker rollback FAILED" "rotating_light" "urgent"
    finish_exit 2
  fi
  point_link "$PREVIOUS_LINK" "$FROM" || log "WARNING: could not repoint $PREVIOUS_LINK"
  start_app || true
  failed_tag_add "$FROM"
  if ! verify_release "$TO"; then
    # Kept: the journal (and with it the sync pause) until a rerun gets TO healthy.
    log "ERROR: $TO is not healthy after the rollback: $VERIFY_REASON; the journal $JOURNAL is kept"
    clear_flag
    send "[${ALERT_NAME}] URGENT: rollback ${how} ${FROM} → ${TO} is not healthy (${VERIFY_REASON}); $(hold_app_note). Syncs stay paused while ${JOURNAL} exists. Fix the cause, then run: sudo ${OPS_BIN}/auto-update.sh --resume" \
      "Price checker rollback FAILED" "rotating_light" "urgent"
    finish_exit 2
  fi
  sync_pause_clear
  journal_clear
  clear_flag
  SWITCH_ACTIVE=0
  send "[${ALERT_NAME}] Rolled back ${how}: ${FROM} → ${TO}. ${FROM} is skipped by nightly updates until it is removed from ${FAILED_TAGS_FILE}." \
    "Price checker rolled back" "leftwards_arrow_with_hook" "default"
  exit_config_errors
  exit 0
}
# A journal was resolved despite configuration errors: now report them and fail (exit 1).
exit_config_errors() {
  ((${#CONFIG_ERRORS[@]})) || return 0
  log "ERROR: configuration error: $(printf '%s; ' "${CONFIG_ERRORS[@]}" | sed 's/; $//') (the interrupted switch was resolved first)"
  exit 1
}

# Verified before the interruption, not committed: restart it and commit, or roll back
# in full (database included). Syncs stayed paused since before the stop, so restoring
# the pre-update copy loses no sync.
resume_verified() { # forward | back
  if [[ "$1" != forward ]]; then
    J_REASON="rollback requested (--rollback) before ${TO} was committed"
    rollback_update
    return 0
  fi
  START_OK=1
  { stop_service && point_link "$CURRENT_LINK" "$TO" && start_app; } || START_OK=0
  if ((START_OK)) && verify_release "$TO" gate; then
    commit_update
    return 0
  fi
  ((START_OK)) || VERIFY_REASON="could not restart $SERVICE on $TO"
  J_REASON="$TO was verified before the interruption but is not healthy now: $VERIFY_REASON"
  log "ERROR: $J_REASON"
  rollback_update
}

# Committed before the interruption: never rolled back. current must point at TO and TO
# must answer healthy before the journal goes (after a reboot the unit's ExecCondition=
# kept the app from starting); otherwise hold. The app is restarted, as on every resume,
# so a run after a held one (cause fixed) does not just re-check the same failed process.
resume_committed() {
  local cur
  cur="$(release_of "$CURRENT_LINK")"
  stop_service || hold_switch "could not stop $SERVICE to restart the committed $TO"
  if [[ "$cur" != "$TO" ]]; then
    log "current -> ${cur:-nothing}, not the committed $TO: pointing it back at $TO"
    point_link "$CURRENT_LINK" "$TO" || hold_switch "could not point $CURRENT_LINK back at the committed $TO"
  fi
  start_app || hold_switch "systemctl start $SERVICE failed on the committed $TO"
  verify_release "$TO" || hold_switch "the committed $TO is not healthy ($VERIFY_REASON); a committed release is never rolled back automatically"
  commit_update
}

# Resolve an interrupted switch. $1: forward (normal run: verify a started release and
# commit it, or roll back) or back (--rollback: never commit an unverified release).
resume_journal() {
  local direction="$1" rank
  if ! journal_read; then
    send "[${ALERT_NAME}] URGENT: auto-update found an unreadable switch journal ${JOURNAL}; not touching anything. Needs a human." \
      "Price checker update blocked" "rotating_light" "urgent"
    die "the switch journal $JOURNAL is unreadable or invalid; check the app and remove it by hand"
  fi
  FROM="$J_FROM" TO="$J_TO" PRE_COPY="$J_PRE_COPY" SHA="$J_SHA"
  rank="$(phase_rank "$J_PHASE")"
  log "found an interrupted switch ($J_KIND $FROM -> $TO, phase $J_PHASE, last written $J_UPDATED); resolving it first"
  if [[ "$DRY_RUN" == 1 ]]; then
    log "would resume it ($direction); nothing else would be done this run"
    exit 0
  fi
  set_flag "resume $FROM -> $TO"
  # This run holds the lock and owns the switch now: a permit left by a held run becomes
  # its own (removed when it stops the app, kept while it verifies).
  if [[ -e "$START_FLAG" || -L "$START_FLAG" ]]; then permit_write || true; fi
  SWITCH_ACTIVE=1
  RESUMING=1
  if [[ "$J_KIND" == manual ]]; then
    manual_rollback_finish
  fi
  [[ -n "$J_REASON" ]] || J_REASON="an earlier run was interrupted (phase $J_PHASE)"
  # The disk wins over the journal: `switched` is written before current moves, so current
  # on TO means the switch happened, whatever earlier phase the journal shows.
  if ((rank < $(phase_rank switched))) && [[ "$(release_of "$CURRENT_LINK")" == "$TO" ]]; then
    log "current already points at $TO: resuming from phase switched, not $J_PHASE"
    J_PHASE=switched
    rank="$(phase_rank switched)"
  fi
  if ((rank == $(phase_rank committed))); then
    log "$TO was committed before the interruption: finishing the commit (never rolled back)"
    resume_committed
    [[ "$direction" == forward ]] || log "run --rollback again to go back to $FROM (code only)"
    return 0
  fi
  if ((rank <= $(phase_rank snapshotted))); then
    abort_before_switch "an earlier run was interrupted before the switch (phase $J_PHASE)"
  fi
  sync_pause_set "resume $FROM -> $TO" || log "WARNING: could not refresh $SYNC_PAUSE_FILE"
  if ((rank >= $(phase_rank rollback))); then
    rollback_update
  elif ((rank == $(phase_rank verified))); then
    resume_verified "$direction"
  elif [[ "$direction" == back ]]; then
    J_REASON="rollback requested (--rollback) while ${TO} was not yet verified"
    rollback_update
  else
    # switched / started: start TO again from a stopped service and verify it.
    if ! stop_service; then
      J_REASON="could not stop $SERVICE while resuming"
      rollback_update
    elif ! point_link "$CURRENT_LINK" "$TO"; then
      J_REASON="could not point $CURRENT_LINK at $TO while resuming"
      rollback_update
    else
      start_and_verify
    fi
  fi
}

# --- Start ---------------------------------------------------------------------------
if [[ "$DRY_RUN" == 1 ]]; then
  RUN_LOG="$(mktemp)"
  TMP_ITEMS+=("$RUN_LOG")
  log "DRY RUN: nothing will be changed"
else
  mkdir -p -- "$STATE_DIR/logs"
  chmod 700 -- "$STATE_DIR"
  RUN_LOG="$STATE_DIR/logs/run-$STAMP.log"
  : >"$RUN_LOG" 2>/dev/null || RUN_LOG=""
fi

# --- Lock ----------------------------------------------------------------------------
# Everything below reads the install's state only after the lock is held.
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

# A release directory a link may point at: a real directory with the build and the
# package.json version of its tag.
release_valid() { # TAG
  local d="$RELEASES/$1" v
  [[ "$1" =~ $TAG_RE && -d "$d" && ! -L "$d" && -f "$d/package.json" && -f "$d/.next/BUILD_ID" ]] || return 1
  if command -v jq >/dev/null 2>&1; then
    v="$(jq -r 'if type == "object" then (.version // empty) else empty end' -- "$d/package.json" 2>/dev/null)" || return 1
  else
    v="$(sed -n 's/^[[:space:]]*"version"[[:space:]]*:[[:space:]]*"\([^"]*\)".*/\1/p' -- "$d/package.json" | head -n 1)"
  fi
  [[ "$v" == "${1#v}" ]]
}
# `current` missing while a valid journal waits (a crash between the link's removal and
# its rename cannot cause it, a hand or a filesystem repair can): recreate it on the
# release the journal's phase says is live, if that release is there and valid. The
# resume then repoints it as its phase requires. Every other mode needs the layout as is.
recover_current_link() {
  local t rank
  [[ -e "$JOURNAL" && ! -e "$CURRENT_LINK" && ! -L "$CURRENT_LINK" && -d "$RELEASES" ]] || return 1
  journal_read || return 1
  rank="$(phase_rank "$J_PHASE")"
  # Update: TO from `switched` until a rollback starts, FROM otherwise. Manual: FROM, the
  # release that was running.
  if [[ "$J_KIND" == update ]] && ((rank >= $(phase_rank switched) && rank < $(phase_rank rollback))); then t="$J_TO"; else t="$J_FROM"; fi
  release_valid "$t" || {
    log "ERROR: $CURRENT_LINK is missing and $RELEASES/$t (the live release for phase $J_PHASE) is missing or not a valid release"
    return 1
  }
  [[ "$DRY_RUN" == 0 ]] || {
    log "$CURRENT_LINK is missing: would recreate it on $t (journal $J_KIND $J_FROM -> $J_TO, phase $J_PHASE)"
    return 0
  }
  point_link "$CURRENT_LINK" "$t" || return 1
  log "WARNING: $CURRENT_LINK was missing: recreated it on $t (journal $J_KIND $J_FROM -> $J_TO, phase $J_PHASE, release checked)"
}
if [[ ! -L "$CURRENT_LINK" ]] && ! recover_current_link; then
  die "$APP_BASE is not a release-directory install (no releases/ or current link); run scripts/migrate-to-release-layout.sh first"
fi
[[ -d "$RELEASES" && ( -L "$CURRENT_LINK" || "$DRY_RUN" == 1 ) ]] || die "$APP_BASE is not a release-directory install (no releases/ or current link); run scripts/migrate-to-release-layout.sh first"
[[ -d "$MIRROR" ]] || die "no repository mirror at $MIRROR; run scripts/migrate-to-release-layout.sh first"

if [[ "$DRY_RUN" == 0 ]]; then
  # shared/ is closed to everyone but root and the app group (the build user is not in it).
  chown_root "root:$APP_GROUP" "$SHARED"
  chmod 750 -- "$SHARED"
  install -d -m 750 -- "$SHARED_STATE"
  chown_root "root:$APP_GROUP" "$SHARED_STATE"
  chmod 755 -- "$RELEASES"
  # The mirror is root's alone; the build gets the tree through git archive.
  if [[ -d "$MIRROR" ]]; then chmod 700 -- "$MIRROR"; fi
fi

# --- Interrupted switch --------------------------------------------------------------
if [[ -e "$JOURNAL" ]]; then
  if ((${#CONFIG_ERRORS[@]})) && [[ "$DRY_RUN" == 0 ]]; then
    send "[${ALERT_NAME}] Auto-update configuration error: $(printf '%s; ' "${CONFIG_ERRORS[@]}")an interrupted switch is resolved now with safe defaults; fix the configuration, or the next run stops." \
      "Price checker update configuration error" "warning" "high"
  fi
  if [[ "$DO_ROLLBACK" == 1 ]]; then resume_journal back; else resume_journal forward; fi
  housekeeping
  if [[ "$UPDATE_RESULT" == ok ]]; then
    install_ops_scripts "$SHA" || log "WARNING: installing ops scripts failed"
    exit_config_errors
    exit 0
  fi
  exit 1
fi
((${#CONFIG_ERRORS[@]} == 0)) || die "configuration error: $(printf '%s; ' "${CONFIG_ERRORS[@]}" | sed 's/; $//')"
nothing_pending

CURRENT_TAG="$(release_of "$CURRENT_LINK")"
[[ -n "$CURRENT_TAG" ]] || die "$CURRENT_LINK does not point at a release directory"
[[ "$CURRENT_TAG" =~ $TAG_RE ]] || die "$CURRENT_LINK points at '$CURRENT_TAG', not a vX.Y.Z release"
PREVIOUS_TAG="$(release_of "$PREVIOUS_LINK")"

# --- Manual rollback -----------------------------------------------------------------
if [[ "$DO_ROLLBACK" == 1 ]]; then
  [[ -n "$PREVIOUS_TAG" ]] || die "no previous release ($PREVIOUS_LINK is missing or broken); nothing to roll back to"
  [[ "$PREVIOUS_TAG" =~ $TAG_RE ]] || die "$PREVIOUS_LINK points at '$PREVIOUS_TAG', not a vX.Y.Z release"
  [[ "$PREVIOUS_TAG" != "$CURRENT_TAG" ]] || die "previous and current are both $CURRENT_TAG"
  FROM="$CURRENT_TAG" TO="$PREVIOUS_TAG"
  if [[ "$DRY_RUN" == 1 ]]; then
    log "would stop $SERVICE, point current at $TO (now $FROM), start it and check health"
    log "would record $FROM as failed so nightly runs skip it; the database is NOT restored"
    exit 0
  fi
  log "rolling back: $FROM -> $TO (code only; the database is not restored)"
  J_KIND=manual J_FROM="$FROM" J_TO="$TO" J_SHA="" J_PRE_COPY="" J_PRE_SIZE="" J_PRE_SHA256="" J_PRE_SCHEMA=""
  J_STAGED="" J_ASIDE="" J_REASON="--rollback"
  set_flag "rollback $FROM -> $TO"
  journal_write stopping || die "could not write the switch journal $JOURNAL"
  SWITCH_ACTIVE=1
  manual_rollback_finish
fi

# --- Tag signatures required for AUTO_UPDATE=on ----------------------------------------
if [[ "$AUTO_UPDATE" == on && "$VERIFY_SIGNATURES" != 1 ]]; then
  if [[ "$ALLOW_UNSIGNED" != 1 ]]; then
    alert_once "unsigned" "[${ALERT_NAME}] Auto-update refused to run: AUTO_UPDATE=on needs tag signature checks. Set AUTO_UPDATE_ALLOWED_SIGNERS in ${CONF_FILE} (docs: Tag signatures), or AUTO_UPDATE_ALLOW_UNSIGNED=1 there to deploy unsigned tags." \
      "Price checker update blocked" "warning" "high"
    die "AUTO_UPDATE=on without tag signature checks: set AUTO_UPDATE_ALLOWED_SIGNERS (or AUTO_UPDATE_ALLOW_UNSIGNED=1) in $CONF_FILE"
  fi
  log "WARNING: AUTO_UPDATE=on without tag signature checks (AUTO_UPDATE_ALLOW_UNSIGNED=1 in $CONF_FILE)"
fi

# --- Pick the release ----------------------------------------------------------------
GIT_Q="$MIRROR" # repository the tags are read from
fetch_refspecs=("+refs/heads/$MAIN_BRANCH:refs/heads/$MAIN_BRANCH" '+refs/tags/*:refs/tags/*')
if [[ "$DRY_RUN" == 1 ]]; then
  # Fetch into a throwaway repository that borrows the mirror's objects, so the mirror
  # itself is not changed.
  GIT_Q="$(mktemp -d)"
  TMP_ITEMS+=("$GIT_Q")
  git init -q --bare "$GIT_Q"
  echo "$MIRROR/objects" >"$GIT_Q/objects/info/alternates"
fi
log "fetching $MAIN_BRANCH and tags from $REPO_URL"
fetch_rc=0
fetch_out="$(timeout "$FETCH_TIMEOUT" git --git-dir="$GIT_Q" fetch -q --prune --no-tags "$REPO_URL" "${fetch_refspecs[@]}" 2>&1)" || fetch_rc=$?
if ((fetch_rc != 0)); then
  ((fetch_rc == 124)) && fetch_out="timed out after ${FETCH_TIMEOUT}s"
  log "git fetch from $REPO_URL: $fetch_out"
  alert_once "fetch" "[${ALERT_NAME}] Auto-update could not check for new releases: git fetch failed ($(printf '%s' "$fetch_out" | head -n 1 | cut -c 1-200))." \
    "Price checker update check failed" "warning" "default"
  die "git fetch from $REPO_URL failed"
fi
git --git-dir="$GIT_Q" rev-parse -q --verify "refs/heads/$MAIN_BRANCH^{commit}" >/dev/null ||
  die "the mirror has no $MAIN_BRANCH branch"

if [[ "$VERIFY_SIGNATURES" == 1 ]]; then
  if [[ -z "$ALLOWED_SIGNERS" ]] || ! trusted_file "$ALLOWED_SIGNERS"; then
    alert_once "signers" "[${ALERT_NAME}] Auto-update refused to run: AUTO_UPDATE_VERIFY_SIGNATURES=1 but AUTO_UPDATE_ALLOWED_SIGNERS ('${ALLOWED_SIGNERS}') is not a root-owned file." \
      "Price checker update blocked" "warning" "high"
    die "AUTO_UPDATE_VERIFY_SIGNATURES=1 needs AUTO_UPDATE_ALLOWED_SIGNERS: a root-owned allowed-signers file, not writable by others"
  fi
  command -v ssh-keygen >/dev/null 2>&1 || die "AUTO_UPDATE_VERIFY_SIGNATURES=1 needs ssh-keygen"
  log "tag signatures are verified against $ALLOWED_SIGNERS"
else
  log "tag signatures are not verified (AUTO_UPDATE_VERIFY_SIGNATURES is off in $CONF_FILE)"
fi
# A valid SSH signature from the allowed-signers file, on an annotated tag object that
# names this tag and points at a commit: a signed object of another tag (v1.4.0-rc.1)
# under refs/tags/v1.4.0 fails. SSH only: the object must carry exactly one signature
# block, an SSH one, and no OpenPGP or X.509 block (git would check those with gpg,
# against root's keyring, whatever gpg.format says); gpg itself is replaced by false.
tag_signed() {
  local obj hdr
  [[ "$(git --git-dir="$GIT_Q" cat-file -t "refs/tags/$1" 2>/dev/null)" == tag ]] || return 1
  obj="$(git --git-dir="$GIT_Q" cat-file tag "refs/tags/$1" 2>/dev/null)" || return 1
  hdr="$(printf '%s\n' "$obj" | sed '/^$/q')"
  [[ "$(printf '%s\n' "$hdr" | sed -n 's/^tag //p')" == "$1" ]] || return 1
  [[ "$(printf '%s\n' "$hdr" | sed -n 's/^type //p')" == commit ]] || return 1
  [[ "$(printf '%s\n' "$obj" | grep -c -- '^-----BEGIN [A-Z ]*-----$')" == 1 ]] || return 1
  printf '%s\n' "$obj" | grep -qx -- '-----BEGIN SSH SIGNATURE-----' || return 1
  git --git-dir="$GIT_Q" -c gpg.format=ssh -c "gpg.ssh.allowedSignersFile=$ALLOWED_SIGNERS" \
    -c gpg.program=/bin/false -c gpg.openpgp.program=/bin/false -c gpg.x509.program=/bin/false \
    verify-tag -- "refs/tags/$1" >/dev/null 2>&1
}
pkg_version() { # version in package.json at commit $1
  local json
  json="$(git --git-dir="$GIT_Q" show "$1:package.json" 2>/dev/null)" || return 0
  if command -v jq >/dev/null 2>&1; then
    printf '%s' "$json" | jq -r 'if type == "object" then (.version // empty) else empty end' 2>/dev/null || true
  else
    printf '%s' "$json" | sed -n 's/^[[:space:]]*"version"[[:space:]]*:[[:space:]]*"\([^"]*\)".*/\1/p' | head -n 1
  fi
}

# Highest first; the first tag that passes every check wins. A tag that fails one is
# skipped and never blocks a lower valid tag.
TARGET=""
SKIPPED_FAILED=()
SKIPPED_OFF_MAIN=()
SKIPPED_UNSIGNED=()
SKIPPED_VERSION=()
while IFS= read -r tag; do
  [[ "$tag" =~ $TAG_RE ]] || continue # stable vX.Y.Z only; pre-releases are ignored
  ver_gt "$tag" "$CURRENT_TAG" || break # sorted: nothing below is newer (never a downgrade)
  if [[ -n "$AUTO_UPDATE_PIN" ]] && ver_gt "$tag" "$AUTO_UPDATE_PIN"; then continue; fi
  if [[ "$RETRY_FAILED" == 0 ]] && is_failed_tag "$tag"; then
    SKIPPED_FAILED+=("$tag")
    continue
  fi
  if ! git --git-dir="$GIT_Q" merge-base --is-ancestor "refs/tags/$tag^{commit}" "refs/heads/$MAIN_BRANCH" 2>/dev/null; then
    SKIPPED_OFF_MAIN+=("$tag")
    continue
  fi
  if [[ "$VERIFY_SIGNATURES" == 1 ]] && ! tag_signed "$tag"; then
    SKIPPED_UNSIGNED+=("$tag")
    continue
  fi
  pkg_ver="$(pkg_version "refs/tags/$tag^{commit}")"
  if [[ "$pkg_ver" != "${tag#v}" ]]; then
    SKIPPED_VERSION+=("$tag (says '${pkg_ver}')")
    continue
  fi
  TARGET="$tag"
  break
done < <(git --git-dir="$GIT_Q" for-each-ref --format='%(refname:strip=2)' refs/tags | sort -rV)

if ((${#SKIPPED_FAILED[@]})); then
  log "skipping ${SKIPPED_FAILED[*]}: rolled back before (run with --retry-failed, or remove from $FAILED_TAGS_FILE, to try again)"
fi
if ((${#SKIPPED_OFF_MAIN[@]})); then
  log "skipping ${SKIPPED_OFF_MAIN[*]}: not reachable from $MAIN_BRANCH"
fi
if ((${#SKIPPED_UNSIGNED[@]})); then
  log "skipping ${SKIPPED_UNSIGNED[*]}: no valid signature from $ALLOWED_SIGNERS (on an annotated tag object of that name)"
fi
if ((${#SKIPPED_VERSION[@]})); then
  log "skipping ${SKIPPED_VERSION[*]}: package.json version is not the tag's (tagged without bumping the version)"
fi
if [[ -z "$TARGET" ]]; then
  log "up to date: running $CURRENT_TAG${AUTO_UPDATE_PIN:+ (pinned to $AUTO_UPDATE_PIN)}"
  alert_reset
  exit 0
fi
FROM="$CURRENT_TAG"
TO="$TARGET"
ver_gt "$TO" "$FROM" || die "refusing to deploy $TO: not newer than $FROM" # belt and braces
SHA="$(git --git-dir="$GIT_Q" rev-parse "refs/tags/$TO^{commit}")"
log "newer release: $FROM -> $TO (commit $SHA)"

# --- Notify-only mode ----------------------------------------------------------------
if [[ "$AUTO_UPDATE" == "notify" ]]; then
  if [[ "$(cat -- "$NOTIFIED_FILE" 2>/dev/null || true)" == "$TO" ]]; then
    log "AUTO_UPDATE=notify: $TO already announced"
  elif [[ "$DRY_RUN" == 1 ]]; then
    log "would send: ${TO} available (running ${FROM})"
  else
    send "[${ALERT_NAME}] ${TO} available (running ${FROM}). AUTO_UPDATE=notify: install it with: sudo AUTO_UPDATE=on ${OPS_BIN}/auto-update.sh" \
      "Price checker ${TO} available" "package" "default"
    echo "$TO" >"$NOTIFIED_FILE" 2>/dev/null || log "WARNING: could not write $NOTIFIED_FILE"
  fi
  exit 0
fi

# --- Preflight -----------------------------------------------------------------------
# A running release before 1.3.0 does not report its sync gate: the unit's effective
# SYNC_PAUSE_FILE and SYNC_PAUSE_JOURNAL instead, from Environment= and then each
# EnvironmentFile= (later wins, as in systemd), resolved as the app does.
env_file_gate() { # FILE: "F<SYNC_PAUSE_FILE>" and "J<SYNC_PAUSE_JOURNAL>" lines (parse_kv sets the keys it reads: locals)
  local SYNC_PAUSE_FILE="" SYNC_PAUSE_JOURNAL=""
  parse_kv "$1" 0 SYNC_PAUSE_FILE SYNC_PAUSE_JOURNAL
  printf 'F%s\nJ%s\n' "$SYNC_PAUSE_FILE" "$SYNC_PAUSE_JOURNAL"
}
unit_gate_matches() {
  local kv f line flag="" journal=""
  for kv in $(svc show -p Environment --value "$SERVICE" 2>/dev/null); do
    case "$kv" in SYNC_PAUSE_FILE=*) flag="${kv#*=}" ;; SYNC_PAUSE_JOURNAL=*) journal="${kv#*=}" ;; esac
  done
  while IFS= read -r f; do
    f="${f%% (ignore_errors=*}"
    [[ "$f" == /* && -r "$f" ]] || continue
    while IFS= read -r line; do
      case "$line" in
        F?*) flag="${line#F}" ;;
        J?*) journal="${line#J}" ;;
      esac
    done < <(env_file_gate "$f")
  done < <(svc show -p EnvironmentFiles --value "$SERVICE" 2>/dev/null)
  flag="$(printf '%s' "$flag" | sed 's/^[[:space:]]*//; s/[[:space:]]*$//')"
  journal="$(printf '%s' "$journal" | sed 's/^[[:space:]]*//; s/[[:space:]]*$//')"
  [[ -n "$flag" && -z "$journal" ]] && journal="$(dirname -- "$flag")/switch-in-progress"
  PROBE_GATE=false PROBE_GATE_FLAG="$flag" PROBE_GATE_JOURNAL="$journal"
  [[ -z "$flag" ]] || PROBE_GATE=true
  gate_matches || GATE_REASON="$GATE_REASON (read from the settings of $SERVICE: the running $FROM does not report its gate)"
  [[ -z "$GATE_REASON" ]]
}
preflight_fail() { # KEY MESSAGE
  log "ERROR: preflight: $2"
  [[ "$DRY_RUN" == 1 ]] && exit 1
  alert_once "preflight:$1" "[${ALERT_NAME}] Update to ${TO} not started: $2 (live app unchanged on ${FROM})" \
    "Price checker update not started" "warning" "high"
  exit 1
}
for tool in git flock curl runuser systemctl sqlite3 du df timeout tar pgrep pkill sha256sum setfacl sysctl find; do
  command -v "$tool" >/dev/null 2>&1 || preflight_fail tools "required tool missing: $tool (setfacl: package acl)"
done
# The build user cannot hardlink files it does not own into the release (root chowns it).
[[ "$(sysctl -n fs.protected_hardlinks 2>/dev/null)" == 1 ]] ||
  preflight_fail hardlinks "fs.protected_hardlinks is not 1 (set it: sysctl -w fs.protected_hardlinks=1, and in /etc/sysctl.d/)"
id "$BUILD_USER" >/dev/null 2>&1 || preflight_fail build-user "build user $BUILD_USER does not exist (scripts/migrate-to-release-layout.sh creates it)"
[[ "$(id -u "$BUILD_USER")" != 0 ]] || preflight_fail build-user "build user $BUILD_USER is root (uid 0)"
# (The non-root test mode builds as the app user, the invoking one.)
if [[ "$BUILD_USER" == "$APP_USER" || "$(id -u "$BUILD_USER")" == "$(id -u "$APP_USER" 2>/dev/null)" ]] &&
  ! [[ -n "$NON_ROOT_TEST" && "$BUILD_USER" == "$(id -un)" ]]; then
  preflight_fail build-user "build user $BUILD_USER is the app user $APP_USER"
fi
if [[ "$NON_ROOT_TEST" != 1 ]] && id -nG "$BUILD_USER" | tr ' ' '\n' | grep -qxF -- "$APP_GROUP"; then
  preflight_fail build-user "build user $BUILD_USER is in group $APP_GROUP and could read shared/; remove it from that group"
fi
runuser -u "$BUILD_USER" -- env PATH="$BUILD_PATH" sh -c 'command -v npm && command -v node' >/dev/null 2>&1 ||
  preflight_fail build-path "npm or node is not on the build PATH for $BUILD_USER"
[[ -f "$DB" ]] || preflight_fail db "database not found: $DB"
if [[ -e "$RELEASES/$TO" && "$TO" == "$PREVIOUS_TAG" ]]; then
  preflight_fail previous "$RELEASES/$TO exists and is the previous release; move it away by hand first"
fi

# Processes of the build user: none may outlive a build, since root works on what it left.
# (The non-root test mode builds as the invoking user and skips this.)
build_user_procs() { [[ -z "$NON_ROOT_TEST" ]] && pgrep -u "$BUILD_USER" >/dev/null 2>&1; }
# Remove the build user's crontab and at jobs, then confirm none is left (no spool file, crontab -l shows
# nothing, atq lists none of its jobs); 1 and JOBS_LEFT when one is.
clear_build_user_jobs() {
  local j
  JOBS_LEFT=""
  [[ -z "$NON_ROOT_TEST" ]] || return 0
  if command -v crontab >/dev/null 2>&1; then
    crontab -r -u "$BUILD_USER" 2>/dev/null || true
    if [[ -n "$(crontab -l -u "$BUILD_USER" 2>/dev/null)" ]]; then JOBS_LEFT="its crontab"; fi
  fi
  # crontab -l/-r refuse a user cron.deny lists, even for root, but cron still runs a
  # crontab that user made before: its spool file is removed and checked directly.
  for d in $CRON_SPOOL_DIRS; do
    if [[ -f "$d/$BUILD_USER" || -L "$d/$BUILD_USER" ]]; then rm -f -- "$d/$BUILD_USER" || true; fi
    if [[ -e "$d/$BUILD_USER" || -L "$d/$BUILD_USER" ]]; then JOBS_LEFT="${JOBS_LEFT:+$JOBS_LEFT and }its crontab ($d/$BUILD_USER)"; fi
  done
  if command -v atq >/dev/null 2>&1; then
    for j in $(atq 2>/dev/null | awk -v u="$BUILD_USER" '$NF == u {print $1}'); do atrm "$j" 2>/dev/null || true; done
    if [[ -n "$(atq 2>/dev/null | awk -v u="$BUILD_USER" '$NF == u')" ]]; then JOBS_LEFT="${JOBS_LEFT:+$JOBS_LEFT and }its at jobs"; fi
  fi
  [[ -z "$JOBS_LEFT" ]]
}
# Whether cron (or at) would accept jobs from USER: an allow file exists and lists it, or
# there is none and the deny file does not list it.
sched_permits() { # USER ALLOW DENY
  local f="$3"
  [[ -e "$2" ]] && f="$2"
  if awk -v u="$1" '{gsub(/^[ \t]+|[ \t]+$/, "")} $0 == u {found = 1} END {exit !found}' "$f" 2>/dev/null; then
    [[ "$f" == "$2" ]]
  else
    [[ "$f" != "$2" ]]
  fi
}
stop_build_user() { # SIGKILL every process of the build user; 1 when one survives
  for _ in $(seq 1 50); do
    build_user_procs || return 0
    pkill -KILL -u "$BUILD_USER" 2>/dev/null || true
    sleep 0.2
  done
  ! build_user_procs
}
# Nothing of the build user's may run outside a build: cron and at must refuse its jobs.
if command -v crontab >/dev/null 2>&1 && sched_permits "$BUILD_USER" "$CRON_ALLOW" "$CRON_DENY"; then
  preflight_fail scheduler "cron would accept jobs from the build user $BUILD_USER ($([[ -e "$CRON_ALLOW" ]] && echo "$CRON_ALLOW lists it" || echo "$CRON_DENY does not list it")); remove it from $CRON_ALLOW, or list it in $CRON_DENY when there is no $CRON_ALLOW"
fi
if command -v at >/dev/null 2>&1 && sched_permits "$BUILD_USER" "$AT_ALLOW" "$AT_DENY"; then
  preflight_fail scheduler "at would accept jobs from the build user $BUILD_USER ($([[ -e "$AT_ALLOW" ]] && echo "$AT_ALLOW lists it" || echo "$AT_DENY does not list it")); remove it from $AT_ALLOW, or list it in $AT_DENY when there is no $AT_ALLOW"
fi
# The boot-time resume unit and the app's start gate come as a pair: without the gate a
# boot starts a release mid-switch, without the resume unit nothing resolves the switch.
svc is-enabled --quiet "$RESUME_UNIT.service" ||
  preflight_fail units "$RESUME_UNIT.service is not enabled (sudo systemctl enable $RESUME_UNIT; see deploy/$RESUME_UNIT.service.example)"
exec_cond="$(svc show -p ExecCondition --value "$SERVICE" 2>/dev/null || true)"
if [[ "$exec_cond" != *"$JOURNAL"* || "$exec_cond" != *"$START_FLAG"* ]]; then
  preflight_fail units "the ExecCondition= of $SERVICE does not check $JOURNAL and $START_FLAG (see deploy/price-checker.service.example)"
fi
if [[ "$DRY_RUN" == 0 ]]; then
  # Leftovers of an interrupted build, and a stale copy of the target (neither current nor
  # previous): removed before the disk check, which would count them.
  stop_build_user || preflight_fail build-user "processes of $BUILD_USER survive SIGKILL"
  clear_build_user_jobs || preflight_fail scheduler "could not remove $JOBS_LEFT of $BUILD_USER"
  for d in "$RELEASES"/*.tmp "$RELEASES"/.build-*; do
    if [[ -e "$d" || -L "$d" ]]; then
      log "removing leftover $d"
      rm -rf -- "$d"
    fi
  done
  if [[ -e "$RELEASES/$TO" || -L "$RELEASES/$TO" ]]; then
    log "removing stale $RELEASES/$TO (neither current nor previous); it is rebuilt from the tag"
    rm -rf -- "${RELEASES:?}/$TO"
  fi
fi

# Free space on each filesystem; paths on the same filesystem add up. Always: the
# pre-update copy where pre-update/ lives and a staged copy for a rollback next to the
# database. With $1 = 1 also the release build and npm's cache where releases live.
declare -A NEED_KB=() DEV_PATH=()
need_on() { # PATH KB
  local dev
  dev="$(stat -c %d -- "$1")" || return 1
  NEED_KB[$dev]=$((${NEED_KB[$dev]:-0} + $2))
  DEV_PATH[$dev]="${DEV_PATH[$dev]:-$1}"
}
check_space() { # WITH_BUILD; sets SPACE_LOG, and SPACE_REASON on failure
  local f p dev avail_kb db_kb=0 release_kb
  NEED_KB=() DEV_PATH=() SPACE_LOG="" SPACE_REASON=""
  for f in "$DB" "$DB-wal"; do
    if [[ -f "$f" ]]; then db_kb=$((db_kb + ($(stat -c %s -- "$f") + 1023) / 1024)); fi
  done
  if [[ "$1" == 1 ]]; then
    release_kb="$(du -sk -- "$RELEASES/$CURRENT_TAG/" | awk '{print $1}')"
    need_on "$RELEASES" $((release_kb * 12 / 10 + 262144)) # +20 % and 256 MiB for npm's cache
  fi
  if [[ -d "$PRE_DIR" ]]; then need_on "$PRE_DIR" "$db_kb"; else need_on "$SHARED" "$db_kb"; fi
  need_on "$DATA_DIR" "$db_kb"
  for dev in "${!NEED_KB[@]}"; do
    p="${DEV_PATH[$dev]}"
    avail_kb="$(df -Pk -- "$p" | awk 'NR == 2 {print $4}')"
    SPACE_LOG+=" ${p}: ${avail_kb} KiB free, need ~${NEED_KB[$dev]};"
    if ((avail_kb < NEED_KB[$dev])); then
      SPACE_REASON="not enough disk space on the filesystem of $p: $((avail_kb / 1024)) MiB free, need about $((NEED_KB[$dev] / 1024)) MiB ($([[ "$1" == 1 ]] && echo 'release build, ')pre-update copy and rollback staging: 2 x the $((db_kb / 1024)) MiB database)"
      return 1
    fi
  done
}
check_space 1 || preflight_fail disk "$SPACE_REASON"
probe
probe_healthy || preflight_fail unhealthy "the app is not healthy before the update ($(probe_desc))"
# The sync pause must be in force, as the running app resolved it (Environment= and
# EnvironmentFile= alike): it reports the gate in /api/health from 1.3.0 on. A release
# before 1.3.0 reports none; then the unit's effective settings are read instead (and the
# new release's own report is required while it is verified).
if ver_ge "$FROM" "$FIRST_VERSIONED_TAG" || [[ -n "$PROBE_GATE" ]]; then
  gate_matches || preflight_fail sync-gate "$GATE_REASON; syncs would not be paused during the switch (set SYNC_PAUSE_FILE=$SYNC_PAUSE_FILE in the unit, see deploy/price-checker.service.example, and leave it and SYNC_PAUSE_JOURNAL out of .env)"
else
  unit_gate_matches || preflight_fail sync-gate "$GATE_REASON; syncs would not be paused during the switch (set SYNC_PAUSE_FILE=$SYNC_PAUSE_FILE in the unit, see deploy/price-checker.service.example, and leave it and SYNC_PAUSE_JOURNAL out of .env)"
fi
log "preflight ok:${SPACE_LOG} health ${PROBE_STATUS}, sync gate on $SYNC_PAUSE_FILE"

if [[ "$DRY_RUN" == 1 ]]; then
  log "would build $TO ($SHA) in $RELEASES/$TO.tmp as $BUILD_USER (npm ci && npm run build, SQLITE_PATH on a throwaway database)"
  log "would pause syncs ($SYNC_PAUSE_FILE), stop $SERVICE, copy $DB to $PRE_DIR/ with VACUUM INTO, point current at $TO, start it and require $VERIFY_PROBES healthy answers from $HEALTH_URL"
  log "on failure: point current back at $FROM, restore that copy (failed database files moved aside) and notify"
  exit 0
fi

# --- Build ---------------------------------------------------------------------------
TMP_REL="$RELEASES/$TO.tmp"
BUILD_WORK="$RELEASES/.build-$TO" # build user's HOME, npm cache and throwaway database
build_fail() { # KEY MESSAGE
  log "ERROR: build of $TO failed: $2"
  stop_build_user || log "WARNING: processes of $BUILD_USER survive SIGKILL"
  clear_build_user_jobs || log "WARNING: could not remove $JOBS_LEFT of $BUILD_USER"
  rm -rf -- "$TMP_REL" "$BUILD_WORK"
  alert_once "build:$1" "[${ALERT_NAME}] Update to ${TO} failed during build (live app unchanged on ${FROM}): $2. Log: $(log_tail 12)" \
    "Price checker update failed" "warning" "high"
  exit 1
}
# 0 when every file of DIR with more than one hard link has all its names inside DIR (the
# number of its names found there equals its link count); LINKS_REASON says why not.
links_outside() { # DIR
  local scan bad
  LINKS_REASON=""
  # Inode and link count only: names (which the build chose, newlines included) never
  # reach the counting. Every link of a multi-link file must be inside DIR.
  scan="$(find "$1" -xdev ! -type d -links +1 -printf '%i %n\n' 2>/dev/null)" || {
    LINKS_REASON="could not scan $1 for hard links"
    return 1
  }
  bad="$(printf '%s\n' "$scan" | awk 'NF == 2 {n[$1]++; links[$1] = $2} END {for (i in n) if (n[i] != links[i]) {print i; exit}}')"
  [[ -z "$bad" ]] && return 0
  LINKS_REASON="the build left a file with a hard link outside the release ($(find "$1" -xdev -inum "$bad" -printf '%P' -quit 2>/dev/null | tr -c '[:print:]' '?'))"
  return 1
}
BUILD_GROUP="$(id -gn "$BUILD_USER")"
install -d -o "$APP_USER" -g "$APP_GROUP" -m 700 -- "$PRE_DIR"

log "building $TO ($SHA) in $TMP_REL as $BUILD_USER"
install -d -o "$BUILD_USER" -g "$BUILD_GROUP" -m 700 -- "$TMP_REL" "$BUILD_WORK" "$BUILD_WORK/home" "$BUILD_WORK/db"
# The tree of the verified commit, unpacked by the build user (no .git in the release).
git --git-dir="$GIT_Q" archive --format=tar "$SHA" | runuser -u "$BUILD_USER" -- tar -x -C "$TMP_REL" -f - ||
  build_fail extract "could not unpack $SHA"

# The build imports the database module, which opens and migrates SQLITE_PATH: point it
# at a throwaway file. env -i keeps root's environment (and .env values) out of the build.
# timeout runs the build in its own process group and kills the whole group (npm and
# every child) on expiry, SIGKILL 60 s after SIGTERM. Output goes to a file, not a pipe:
# a process left behind holding the pipe would keep this run waiting.
BUILD_OUT="$(mktemp)"
TMP_ITEMS+=("$BUILD_OUT")
set +e
# shellcheck disable=SC2016 # $1 is expanded by the inner sh
timeout --kill-after=60 "$BUILD_TIMEOUT" \
  runuser -u "$BUILD_USER" -- env -i HOME="$BUILD_WORK/home" PATH="$BUILD_PATH" LANG=C.UTF-8 \
  NEXT_TELEMETRY_DISABLED=1 npm_config_cache="$BUILD_WORK/home/.npm" npm_config_update_notifier=false \
  SQLITE_PATH="$BUILD_WORK/db/build.db" \
  sh -c 'cd "$1" && npm ci --no-audit --no-fund && npm run build' build "$TMP_REL" \
  9>&- >"$BUILD_OUT" 2>&1 </dev/null
build_rc=$?
set -e
while IFS= read -r l; do log "build: $l"; done < <(head -c 1048576 -- "$BUILD_OUT")
case "$build_rc" in
  0) ;;
  124 | 137) build_fail timeout "the build did not finish within ${BUILD_TIMEOUT}s and was killed" ;;
  *) build_fail "exit-$build_rc" "npm ci / npm run build exited with status $build_rc" ;;
esac

# Before root touches anything the build user made:
#  1. no build-user process is left: one still running 5 s after the build fails it (it
#     could swap a path for a symlink under root's feet);
#  2. the tree is closed: root-owned at the top first (nothing of the build user's can
#     enter it after that), then all of it, without following links;
#  3. every path root writes to below is a real file or directory, never a symlink.
for _ in $(seq 1 25); do
  build_user_procs || break
  sleep 0.2
done
if build_user_procs; then
  log "still running as $BUILD_USER: $(pgrep -a -u "$BUILD_USER" | head -n 3 | tr '\n' ';')"
  build_fail lingering "processes of $BUILD_USER were still running after the build (killed); the build is not used"
fi
{ chown_root -h root:root "$TMP_REL" "$BUILD_WORK" && chmod 700 -- "$TMP_REL" "$BUILD_WORK"; } ||
  build_fail perms "could not close $TMP_REL"
stop_build_user || build_fail lingering "processes of $BUILD_USER survive SIGKILL"
clear_build_user_jobs || build_fail scheduler "could not remove $JOBS_LEFT of $BUILD_USER (cron/at jobs the build left)"
rm -rf -- "$BUILD_WORK" # npm cache and throwaway database: never kept
# ACLs the build user set (a named-user entry, a default ACL) would survive the chown and
# chmod below: removed first, without following links. No file may have a hard link
# outside the tree: chown would change that other name's owner too. Links inside the
# tree are fine (npm ci hard-links package binaries, esbuild's for one).
setfacl -R -P -b -k -- "$TMP_REL" || build_fail perms "could not remove ACLs from $TMP_REL"
links_outside "$TMP_REL" || build_fail hardlink "$LINKS_REASON"
chown_root -hR "root:$APP_GROUP" "$TMP_REL" || build_fail perms "could not chown $TMP_REL"
chmod -R u+rwX,g+rX,g-w,o-rwx -- "$TMP_REL" || build_fail perms "could not chmod $TMP_REL"
real_or_absent() { # PATH d|f: not a symlink; absent, or a directory (d) / regular file (f)
  [[ ! -L "$1" ]] || return 1
  [[ ! -e "$1" ]] || [[ "$2" == d && -d "$1" ]] || [[ "$2" == f && -f "$1" ]]
}
planted=()
for p in .next:d .next/cache:d .next/BUILD_ID:f public:d public/kiosk-screensaver.png:f .release-commit:f package.json:f; do
  real_or_absent "$TMP_REL/${p%:*}" "${p##*:}" || planted+=("${p%:*}")
done
((${#planted[@]} == 0)) || build_fail planted "the build left a symlink or the wrong kind of file at ${planted[*]} (paths root writes to)"
[[ -f "$TMP_REL/package.json" ]] || build_fail extract "the release has no package.json"
[[ -f "$TMP_REL/.next/BUILD_ID" ]] || build_fail no-build-id "the build produced no .next/BUILD_ID"

# Read-only for the app (root:pricechecker, no write bit), closed to everyone else
# (including the build user). next start writes only .next/cache (image optimizer).
rm -rf -- "$TMP_REL/.next/cache"
install -d -m 750 -- "$TMP_REL/.next/cache" "$TMP_REL/public"
# Releases before 1.3.0 write the logo into public/: link that to shared/.
rm -f -- "$TMP_REL/public/kiosk-screensaver.png" "$TMP_REL/.release-commit"
ln -s -- "$SHARED/public/kiosk-screensaver.png" "$TMP_REL/public/kiosk-screensaver.png"
printf '%s\n' "$SHA" >"$TMP_REL/.release-commit"
chmod 640 -- "$TMP_REL/.release-commit"
chown_root -h "root:$APP_GROUP" "$TMP_REL/public" "$TMP_REL/public/kiosk-screensaver.png" "$TMP_REL/.release-commit"
chown_root "$APP_USER:$APP_GROUP" "$TMP_REL/.next/cache"
# On disk before anything can point at it: after a power cut the switch journal may send
# the boot-time resume forward to this release (unflushed, its files come back empty).
sync -f -- "$TMP_REL" || build_fail sync "could not flush $TMP_REL to disk (syncfs)"
mv -T -- "$TMP_REL" "$RELEASES/$TO" || build_fail rename "could not rename $TMP_REL"
sync -- "$RELEASES" || build_fail sync "could not flush $RELEASES to disk"
log "built $RELEASES/$TO"

# --- Switch --------------------------------------------------------------------------
# The build took a while: the copy and a rollback must still fit.
check_space 0 || preflight_fail disk-switch "$SPACE_REASON; $RELEASES/$TO is built but was not switched to"
PRE_COPY="$PRE_DIR/price-checker-$STAMP-$FROM-to-$TO.db"
update_switch

housekeeping
if [[ "$UPDATE_RESULT" == ok ]]; then
  install_ops_scripts "$SHA" || log "WARNING: installing ops scripts failed"
  exit 0
fi
exit 1
