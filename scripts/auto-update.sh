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
#      resume unit enabled for boot ("enabled", linked in multi-user.target.wants), the
#      app unit's current start gate (no daemon-reload pending; ExecCondition= run as
#      root, exactly the example unit's one-line gate with our journal, permit and updater
#      paths, read from the unit files themselves and as loaded; the drop-ins on disk are
#      the ones loaded), leftovers of
#      interrupted builds removed, free disk on each filesystem (release + 2 x (database
#      + WAL)), current health, and the sync gate: as the running app reports it in
#      /api/health from 1.3.0 on (enabled, on the sha256 of our flag and journal paths),
#      and as the unit's environment gives it to the next start: SYNC_PAUSE_FILE and
#      SYNC_PAUSE_JOURNAL both set explicitly, only by the unit's Environment= (read over
#      D-Bus); an EnvironmentFile= that contains SYNC_PAUSE_ anywhere, cannot be read or
#      uses globs, an UnsetEnvironment= or PassEnvironment= naming them, SYNC_PAUSE_ in the
#      service manager's environment, or in a .env file next start loads from the release,
#      is refused. Every systemd read these checks use fails closed. Both gates are
#      checked again after the build, right before the switch, and the sync gate again
#      before the new release starts.
#      Alerts once per tag and reason (marked only once the webhook took it).
#   7. build releases/<tag>.tmp as the build user (pricechecker-build, no access to
#      shared/ or other releases), with a throwaway SQLITE_PATH and a per-build npm cache,
#      under timeout --kill-after. Then, before root touches anything in it: every
#      build-user process is gone (one still running fails the build) and its cron/at
#      jobs are removed (confirmed, or the build fails), ACLs are stripped, no file has a
#      hard link outside the tree, the tree is root:pricechecker and read-only for the
#      app, and no path root writes to is a symlink (one is fails the build).
#   8. switch, journalled phase by phase (each phase written and fsynced before the step
#      it names): check the start gate and the unit's sync gate again (a failure stops
#      here: not started, FROM keeps running), pause syncs and alerts, stop the app,
#      copy the database with VACUUM INTO
#      (+ quick_check, size and hash recorded), switch `current` (directory fsynced), start
#      the app. The free space for the copy and a rollback is checked again right before.
#      While the journal exists the app unit's ExecCondition= lets only the updater start
#      the app (start permit UPDATER_START_FLAG, see "Start permit"): never a boot, never
#      the old release behind its back. A start the condition skipped counts as failed.
#   9. verify /api/health: a healthy answer within VERIFY_TIMEOUT, then VERIFY_PROBES
#      consecutive healthy answers VERIFY_PROBE_INTERVAL apart, each reporting the tag's
#      version (required from v1.3.0; older releases may report none) and the sync gate
#      on our paths and paused (from v1.3.0), all from the process the start started:
#      the unit's MainPID and NRestarts must not change (a crash that Restart= repaired
#      between two probes fails it; no reading right after the start fails it too). That
#      baseline is journalled with the boot id: a resume in the same boot rolls back a
#      release that restarted since
#  10. on failure: stop, switch back, stage the pre-update copy next to the database,
#      quick_check and fsync it, move the failed database files aside (-wal/-shm first),
#      rename the staged copy into place, fsync it and both directories (again on every
#      resume; a failed fsync holds), start and verify. If that fails too: urgent alert
#      (journal kept). Until `committed`, every failure rolls back in full. A link or a
#      journal removal that cannot be fsynced holds too.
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
# Run it as $APP_BASE/bin/auto-update.sh (that full path; the units do): the app unit's
# start gate recognizes the updater by it. Other paths are refused, except for --dry-run.
# Paths and tuning (environment only): APP_BASE (/opt/pricechecker), APP_USER
# (pricechecker), BUILD_USER (pricechecker-build), SERVICE (price-checker), MAIN_BRANCH
# (main), STATE_DIR ($STATE_DIRECTORY or /var/lib/price-checker-update), MAINTENANCE_FLAG
# (/run/price-checker/maintenance), UPDATER_START_FLAG (/run/price-checker/updater-start,
# must match the app unit's ExecCondition=), RESUME_UNIT (price-checker-update-resume),
# SYSTEMD_DIR (/etc/systemd/system; where the resume unit's boot link is checked, and
# drop-ins are looked for in place of /etc/systemd/system),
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
SYSTEMD_DIR="${SYSTEMD_DIR:-/etc/systemd/system}"
# The app unit's start gate must carry this mark (deploy/price-checker.service.example):
# an older gate is refused, since it lacks checks this updater relies on.
START_GATE_MARK="g=price-checker-start-gate-v2;"
# That gate's script, exactly as deploy/price-checker.service.example has it (and as systemd
# stores it: "$$" becomes "$" only when it runs), with @STATE@ (shared/state), @JOURNAL@,
# @PERMIT@ (UPDATER_START_FLAG) and @UPDATER@ ($OPS_BIN/auto-update.sh) for the paths.
# The preflight compares the unit's gate line (byte for byte, one line) and the loaded gate
# with it; keep the two in step.
# shellcheck disable=SC2016 # literal: the unit's script, not expanded here
START_GATE_TEMPLATE='g=price-checker-start-gate-v2; s=@STATE@; j=@JOURNAL@; p=@PERMIT@; u=@UPDATER@; ls "$$s" >/dev/null 2>&1 || exit 1; [ -e "$$j" ] || [ -L "$$j" ] || exit 0; [ -f "$$p" ] || exit 1; pid=$$(sed -n "s/^PID=//p" "$$p"); st=$$(sed -n "s/^START=//p" "$$p"); case "$$pid" in ""|*[!0-9]*) ;; *) [ -n "$$st" ] && [ "$$(sed -n "s/.*) //p" /proc/$$pid/stat 2>/dev/null | cut -d " " -f 20)" = "$$st" ] && grep -qzxF -- "$$u" /proc/$$pid/cmdline 2>/dev/null && exit 0 ;; esac; h=$$(sed -n "s/^HELD_JOURNAL_SHA256=//p" "$$p"); [ -n "$$h" ] && [ "$$(sha256sum <"$$j" | cut -c 1-64)" = "$$h" ] && exit 0; exit 1'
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
# The app unit's start gate recognizes the updater by this exact path in its command line
# (see "Start permit"): run from anywhere else, its starts would be skipped mid-switch.
if [[ "$DRY_RUN" == 0 && "$0" != "$OPS_BIN/auto-update.sh" ]]; then
  die "run it as $OPS_BIN/auto-update.sh (that full path, as the units do): the app unit's start gate lets only that command start the app during a switch (now: $0)"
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
# This boot (written into the switch journal: a resume tells a reboot from the same boot).
CUR_BOOT_ID="$(cat /proc/sys/kernel/random/boot_id 2>/dev/null || true)"
if [[ -n "$NON_ROOT_TEST" && -n "${AUTO_UPDATE_TEST_BOOT_ID:-}" ]]; then CUR_BOOT_ID="$AUTO_UPDATE_TEST_BOOT_ID"; fi
# The canonical lowercase UUID only: anything else is an unknown boot, never "another boot".
BOOT_ID_RE='^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$'
[[ "$CUR_BOOT_ID" =~ $BOOT_ID_RE ]] || CUR_BOOT_ID=""
TMP_ITEMS=()
FLAG_SET=0
SWITCH_ACTIVE=0 # 1 while a switch is in progress and no deliberate exit was taken
PERMIT_OWNED=0  # 1 while START_FLAG is the permit this process wrote
HOLD_EXIT=0     # 1 when leaving deliberately with the switch journal kept (a hold)
URGENT_SENT=0   # 1 once this run has sent an urgent alert
# 1 when the run resolved the journal (gone, durably) and leaves with a deliberate, already
# reported outcome that still exits non-zero: a finished rollback, or configuration errors
# reported after the switch was resolved. A --resume ending so is not a resume failure.
RESOLVED_EXIT=0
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
  if [[ "$DO_RESUME" == 1 && "$DRY_RUN" == 0 && "$rc" != 0 && "$URGENT_SENT" == 0 ]] && declare -F send >/dev/null &&
    ! [[ "$RESOLVED_EXIT" == 1 && ! -e "$JOURNAL" && ! -L "$JOURNAL" ]]; then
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
# then fsync the directory so the rename survives a power cut. 1 when either fails
# (POINT_REASON says which): a link that may not survive a power cut is not "switched".
point_link() {
  local link="$1" tag="$2" tmp="$1.new-$$"
  POINT_REASON=""
  if ! { ln -sfn -- "releases/$tag" "$tmp" && mv -Tf -- "$tmp" "$link"; }; then
    rm -f -- "$tmp" 2>/dev/null || true
    POINT_REASON="could not repoint $link at releases/$tag"
    return 1
  fi
  if [[ -n "$NON_ROOT_TEST" && "${AUTO_UPDATE_TEST_LINK_SYNC_FAIL:-}" == "$tag" ]] || ! sync -- "$(dirname -- "$link")"; then
    POINT_REASON="repointed $link at releases/$tag but could not fsync $(dirname -- "$link") (the change may not survive a power cut)"
    log "WARNING: $POINT_REASON"
    return 1
  fi
  return 0
}

SEND_RC=0
send() { # MESSAGE TITLE TAGS PRIORITY; never fatal. SEND_RC: 0 delivered, 2 no webhook, 1 failed
  local rc=0
  if [[ "${4:-}" == urgent ]]; then URGENT_SENT=1; fi
  notify_send "$@" || rc=$?
  SEND_RC="$rc"
  case "$rc" in
    0) log "notification sent: $1" ;;
    2) log "ALERT_WEBHOOK_URL not set; not sending: $1" ;;
    *) log "WARNING: notification failed (HTTP ${NOTIFY_POST_CODE:-none}, curl exit ${NOTIFY_POST_RC})" ;;
  esac
  return 0
}

# Send a failure alert once per (tag, reason key); again only when either changes. Marked
# as sent only once the webhook took it (2xx): a failed or timed-out POST is tried again
# by the next run.
alert_once() { # KEY MESSAGE TITLE TAGS PRIORITY
  local sig="${TO:--}|$1"
  shift
  if [[ "$DRY_RUN" == 1 ]]; then return 0; fi
  if [[ "$(head -n 1 -- "$ALERTED_FILE" 2>/dev/null || true)" == "$sig" ]]; then
    log "already alerted for this failure ($sig); not alerting again"
    return 0
  fi
  send "$@"
  if [[ "$SEND_RC" != 0 ]]; then
    log "alert not delivered; the next run sends it again"
    return 0
  fi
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
# BOOT_ID: the boot of the run that wrote the journal last. MAINPID, NRESTARTS,
# PRESTART_NRESTARTS: the restart watch baseline of that run's last start of the app (see
# "Restart watch"); empty while it has the app stopped.
J_BOOT_ID="" J_MAINPID="" J_NRESTARTS="" J_PRESTART=""
journal_write() { # PHASE: J_PHASE changes only when the phase is on disk
  local tmp="$JOURNAL.tmp-$$"
  if [[ -n "$NON_ROOT_TEST" && "${AUTO_UPDATE_TEST_JOURNAL_FAIL_AT:-}" == "$1" ]]; then
    log "WARNING: could not write the switch journal $JOURNAL (phase $1; test)"
    return 1
  fi
  if {
    printf 'KIND=%s\nFROM=%s\nTO=%s\nSHA=%s\nPRE_COPY=%s\nPRE_SIZE=%s\nPRE_SHA256=%s\nPRE_SCHEMA=%s\nSTAGED=%s\nASIDE=%s\nPHASE=%s\nREASON=%s\nBOOT_ID=%s\nMAINPID=%s\nNRESTARTS=%s\nPRESTART_NRESTARTS=%s\nPID=%s\nUPDATED=%s\n' \
      "$J_KIND" "$J_FROM" "$J_TO" "$J_SHA" "$J_PRE_COPY" "$J_PRE_SIZE" "$J_PRE_SHA256" "$J_PRE_SCHEMA" \
      "$J_STAGED" "$J_ASIDE" "$1" "$(printf '%s' "$J_REASON" | tr -d '\n\r' | cut -c 1-300)" \
      "$CUR_BOOT_ID" "$J_MAINPID" "$J_NRESTARTS" "$J_PRESTART" "$$" "$(date '+%F %T %z')" >"$tmp" &&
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
# Remove the journal durably: unlink, fsync shared/state, and only then remove the start
# permit (until the removal is on disk the journal may come back, and the permit is what
# lets the app start meanwhile). 1 and JOURNAL_CLEAR_REASON when either step fails; the
# caller holds.
journal_clear() {
  JOURNAL_CLEAR_REASON=""
  local t="${AUTO_UPDATE_TEST_JOURNAL_CLEAR_FAIL:-}"
  [[ -n "$NON_ROOT_TEST" ]] || t=""
  if [[ "$t" == unlink ]] || ! rm -f -- "$JOURNAL" 2>/dev/null; then
    JOURNAL_CLEAR_REASON="could not remove the switch journal $JOURNAL"
  elif [[ "$t" == fsync ]] || ! sync -- "$SHARED_STATE" 2>/dev/null; then
    JOURNAL_CLEAR_REASON="removed the switch journal $JOURNAL but could not fsync $SHARED_STATE (the removal may not survive a power cut)"
  fi
  if [[ -n "$JOURNAL_CLEAR_REASON" ]]; then
    log "WARNING: $JOURNAL_CLEAR_REASON"
    return 1
  fi
  permit_remove
  return 0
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
  local PHASE="" REASON="" UPDATED="" BOOT_ID="" MAINPID="" NRESTARTS="" PRESTART_NRESTARTS=""
  parse_kv "$JOURNAL" 0 KIND FROM TO SHA PRE_COPY PRE_SIZE PRE_SHA256 PRE_SCHEMA STAGED ASIDE PHASE REASON UPDATED \
    BOOT_ID MAINPID NRESTARTS PRESTART_NRESTARTS
  J_KIND="$KIND" J_FROM="$FROM" J_TO="$TO" J_SHA="$SHA" J_PRE_COPY="$PRE_COPY" J_PRE_SIZE="$PRE_SIZE"
  J_PRE_SHA256="$PRE_SHA256" J_PRE_SCHEMA="$PRE_SCHEMA" J_STAGED="$STAGED" J_ASIDE="$ASIDE"
  J_PHASE="$PHASE" J_REASON="$REASON" J_UPDATED="$UPDATED"
  J_BOOT_ID="$BOOT_ID" J_MAINPID="$MAINPID" J_NRESTARTS="$NRESTARTS" J_PRESTART="$PRESTART_NRESTARTS"
  # The boot id and the restart watch baseline, field by field: one that is missing or
  # malformed is dropped, so an unknown boot or an incomplete baseline reaches
  # resume_baseline_ok, which rolls back.
  [[ "$J_BOOT_ID" =~ $BOOT_ID_RE ]] || J_BOOT_ID=""
  [[ "$J_MAINPID" =~ ^[1-9][0-9]*$ ]] || J_MAINPID=""
  [[ "$J_NRESTARTS" =~ ^[0-9]+$ ]] || J_NRESTARTS=""
  [[ "$J_PRESTART" =~ ^[0-9]+$ ]] || J_PRESTART=""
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
# sync gate the answering process reports (PROBE_GATE: enabled, true|false, empty when not
# reported; PROBE_GATE_PAUSED: whether it refuses syncs right now; PROBE_GATE_HASH: sha256
# of the flag and journal paths it watches; the paths themselves are never reported).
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
    local g='last | if type == "object" and (.syncGate | type) == "object" then .syncGate'
    PROBE_GATE="$(printf '%s' "$body" | jq -rs "$g | (.enabled | if type == \"boolean\" then tostring else \"\" end) else empty end" 2>/dev/null | head -n 1 || true)"
    PROBE_GATE_PAUSED="$(printf '%s' "$body" | jq -rs "$g | (.paused | if type == \"boolean\" then tostring else \"\" end) else empty end" 2>/dev/null | head -n 1 || true)"
    PROBE_GATE_HASH="$(printf '%s' "$body" | jq -rs "$g | (.pathsSha256 | if type == \"string\" then . else \"\" end) else empty end" 2>/dev/null | head -n 1 || true)"
  else
    PROBE_STATUS="$(printf '%s' "$body" | sed -n 's/^[^"]*"status"[[:space:]]*:[[:space:]]*"\([a-z]*\)".*/\1/p' | head -n 1)"
    PROBE_VERSION="$(printf '%s' "$body" | sed -n 's/.*"version"[[:space:]]*:[[:space:]]*"\([0-9A-Za-z.+-]*\)".*/\1/p' | head -n 1)"
    local gate
    gate="$(printf '%s' "$body" | sed -n 's/.*"syncGate"[[:space:]]*:[[:space:]]*{\([^}]*\)}.*/\1/p' | head -n 1)"
    PROBE_GATE="$(printf '%s' "$gate" | sed -n 's/.*"enabled"[[:space:]]*:[[:space:]]*\(true\|false\).*/\1/p')"
    PROBE_GATE_PAUSED="$(printf '%s' "$gate" | sed -n 's/.*"paused"[[:space:]]*:[[:space:]]*\(true\|false\).*/\1/p')"
    PROBE_GATE_HASH="$(printf '%s' "$gate" | sed -n 's/.*"pathsSha256"[[:space:]]*:[[:space:]]*"\([0-9a-f]*\)".*/\1/p')"
  fi
}
# sha256 of "<flag>\n<journal>", as the app computes it (src/lib/sync-pause.ts).
gate_paths_hash() { printf '%s\n%s' "$1" "$2" | sha256sum | cut -c 1-64; }
GATE_HASH="$(gate_paths_hash "$SYNC_PAUSE_FILE" "$JOURNAL")"
# The answering app pauses syncs on our flag and journal (the hash of its paths is ours)
# and, with $1 = paused, refuses syncs right now. GATE_REASON says why not.
gate_matches() {
  GATE_REASON=""
  if [[ -z "$PROBE_GATE" ]]; then
    GATE_REASON="${HEALTH_URL} reports no sync gate (syncGate)"
  elif [[ "$PROBE_GATE" != true ]]; then
    GATE_REASON="the app's sync gate is off (SYNC_PAUSE_FILE is not set in its environment)"
  elif [[ "$PROBE_GATE_HASH" != "$GATE_HASH" ]]; then
    GATE_REASON="the app's sync gate watches other paths than ${SYNC_PAUSE_FILE} and ${JOURNAL} (pathsSha256 '${PROBE_GATE_HASH}', expected ${GATE_HASH})"
  elif [[ "${1:-}" == paused && "$PROBE_GATE_PAUSED" != true ]]; then
    GATE_REASON="the app reports its sync gate as not paused (paused=${PROBE_GATE_PAUSED:-missing}) while the switch journal exists"
  fi
  [[ -z "$GATE_REASON" ]]
}
# Reads of the app unit from systemd fail closed: a read that fails (exit status checked,
# never taken as empty) or whose output cannot be parsed counts as "not our gate".
# D-Bus (busctl): structured values, as systemd has them loaded. With jq: busctl
# --json=short. Without: busctl's plain output, parsed exactly (strings in double quotes,
# C-escaped: \\ \" \' \n ... \ooo).
bus() { busctl --system "$@" 9>&-; }
# The unit's object path from Manager.LoadUnit, in UNIT_OBJ; 1 when it cannot be read.
# LoadUnit, not GetUnit: systemd unloads a stopped, unreferenced unit that is not
# enabled, and GetUnit then fails (it would refuse right after our own stop).
unit_object_path() {
  local out unit="$SERVICE" m=org.freedesktop.systemd1 ok='^/org/freedesktop/systemd1/unit/[A-Za-z0-9_]+$'
  [[ "$unit" == *.service ]] || unit="$unit.service"
  UNIT_OBJ=""
  if command -v jq >/dev/null 2>&1; then
    out="$(bus --json=short call "$m" /org/freedesktop/systemd1 "$m.Manager" LoadUnit s "$unit" 2>/dev/null)" &&
      UNIT_OBJ="$(printf '%s' "$out" | jq -r 'if type == "object" and .type == "o" and (.data | type) == "array" and (.data | length) == 1 and (.data[0] | type) == "string" then .data[0] else error("not one object path") end' 2>/dev/null)" ||
      UNIT_OBJ=""
  else
    out="$(bus call "$m" /org/freedesktop/systemd1 "$m.Manager" LoadUnit s "$unit" 2>/dev/null)" || out=""
    if [[ "$out" =~ ^o\ \"([^\"]*)\"$ ]]; then UNIT_OBJ="${BASH_REMATCH[1]}"; fi
  fi
  [[ "$UNIT_OBJ" =~ $ok ]] || {
    UNIT_OBJ=""
    return 1
  }
}
# The unit's Environment= as loaded (D-Bus property Environment, a string array): one
# element of UNIT_ENV per entry, in its escaped form without the quotes (JSON with jq,
# busctl's C escapes without). An entry without a backslash is exactly its bytes.
# 1 and ENV_READ_REASON when it cannot be read or parsed.
unit_env_entries() {
  local out rest n tok m=org.freedesktop.systemd1 re='^ "(([^"\\]|\\.)*)"'
  local LC_ALL=C
  UNIT_ENV=() ENV_READ_REASON=""
  if ! command -v busctl >/dev/null 2>&1; then
    ENV_READ_REASON="busctl not found"
    return 1
  fi
  if ! unit_object_path; then
    ENV_READ_REASON="could not read its object path with busctl call LoadUnit"
    return 1
  fi
  if command -v jq >/dev/null 2>&1; then
    if ! out="$(bus --json=short get-property "$m" "$UNIT_OBJ" "$m.Service" Environment 2>/dev/null)"; then
      ENV_READ_REASON="busctl get-property Environment failed"
      return 1
    fi
    if ! out="$(printf '%s' "$out" | jq -r 'if type == "object" and .type == "as" and (.data | type) == "array" and all(.data[]; type == "string") then .data[] | @json else error("not a string array") end' 2>/dev/null)"; then
      ENV_READ_REASON="busctl get-property Environment gave no string array"
      return 1
    fi
    if [[ -n "$out" ]]; then
      while IFS= read -r tok; do
        if [[ ! "$tok" =~ ^\"(.*)\"$ ]]; then
          ENV_READ_REASON="busctl get-property Environment gave an unparseable entry"
          return 1
        fi
        UNIT_ENV+=("${BASH_REMATCH[1]}")
      done <<<"$out"
    fi
  else
    if ! out="$(bus get-property "$m" "$UNIT_OBJ" "$m.Service" Environment 2>/dev/null)"; then
      ENV_READ_REASON="busctl get-property Environment failed"
      return 1
    fi
    if [[ ! "$out" =~ ^as\ (0|[1-9][0-9]{0,5}) ]]; then
      ENV_READ_REASON="busctl get-property Environment gave no string array"
      return 1
    fi
    n="${BASH_REMATCH[1]}" rest="${out:${#BASH_REMATCH[0]}}"
    while [[ "$rest" =~ $re ]]; do
      UNIT_ENV+=("${BASH_REMATCH[1]}")
      rest="${rest:${#BASH_REMATCH[0]}}"
    done
    if [[ -n "$rest" || "${#UNIT_ENV[@]}" != "$n" ]]; then
      UNIT_ENV=()
      ENV_READ_REASON="busctl get-property Environment gave output that is not exactly $n quoted strings"
      return 1
    fi
  fi
}
# A systemctl show property of the app unit, in UNIT_PROP; 1 when systemctl fails.
unit_prop() {
  UNIT_PROP=""
  UNIT_PROP="$(svc show -p "$1" --value "$SERVICE" 2>/dev/null)"
}
# The sync gate the NEXT start of the app gets from its unit. SYNC_PAUSE_FILE and
# SYNC_PAUSE_JOURNAL count only from the unit's own Environment= (as systemd has it
# loaded, read over D-Bus as a string array: unit and drop-ins, later wins), and both must
# be set there explicitly, not empty, to our flag and journal; an entry for either key with
# an escaped (quote, backslash, control or non-ASCII) character is refused. Other entries
# do not matter. Environment files are not parsed: an EnvironmentFile= that contains the
# bytes SYNC_PAUSE_ anywhere (comments included), one without a leading "-" that cannot be
# read, one with glob characters (*?[; systemd expands them), an UnsetEnvironment= or
# PassEnvironment= naming SYNC_PAUSE_, SYNC_PAUSE_ in the service manager's environment
# (systemctl set-environment; every unit inherits it) and, with $1 = the release that
# would start, a .env file that next start loads from it (.env, .env.production,
# .env.local, .env.production.local) containing SYNC_PAUSE_ all count as "not our gate".
# Used by the preflight, right before the switch, right before the new release is started
# and before a verified one is restarted: a release must never start with a gate that is
# off or watches other paths, since it would take syncs that a rollback then loses.
# GATE_REASON says why not.
unit_gate_matches() { # [RELEASE_DIR]
  local kv f rc opt out flag="" journal="" odd="" flag_set=0 journal_set=0 rel="${1:-}"
  GATE_REASON=""
  if ! unit_env_entries; then
    odd="could not read its Environment= over D-Bus ($ENV_READ_REASON)"
  fi
  for kv in ${UNIT_ENV[@]+"${UNIT_ENV[@]}"}; do
    case "$kv" in
      SYNC_PAUSE_FILE=* | SYNC_PAUSE_JOURNAL=*)
        if [[ "$kv" == *\\* ]]; then
          odd="the Environment= entry \"$kv\" has an escaped character (quote, backslash, control or non-ASCII byte)"
        elif [[ "$kv" == SYNC_PAUSE_FILE=* ]]; then
          flag="${kv#*=}" flag_set=1
        else
          journal="${kv#*=}" journal_set=1
        fi
        ;;
    esac
  done
  if ! unit_prop EnvironmentFiles; then
    odd="could not read EnvironmentFiles of $SERVICE from systemd"
  else
    while IFS= read -r f; do
      [[ -n "$f" ]] || continue
      if [[ ! "$f" =~ ^(.+)\ \(ignore_errors=(yes|no)\)$ ]]; then
        odd="EnvironmentFiles entry '$f' cannot be parsed"
        continue
      fi
      f="${BASH_REMATCH[1]}" opt=0
      [[ "${BASH_REMATCH[2]}" == no ]] || opt=1
      if [[ "$f" != /* ]]; then
        odd="EnvironmentFile '$f' (not an absolute path)"
        continue
      fi
      if [[ "$f" == *[*?[]* ]]; then
        odd="EnvironmentFile '$f' (glob characters: systemd would read every file it matches)"
        continue
      fi
      if [[ "$opt" == 1 && ! -e "$f" ]]; then continue; fi # "-" and missing: systemd skips it
      # The whole file, read directly (no pipe): 0 it names SYNC_PAUSE_, 1 it does not,
      # anything else (missing, unreadable, a directory) cannot be checked.
      rc=0
      LC_ALL=C grep -aqF -- SYNC_PAUSE_ "$f" 2>/dev/null || rc=$?
      if [[ "$rc" == 0 ]]; then
        odd="EnvironmentFile $f contains SYNC_PAUSE_ (comments included): SYNC_PAUSE_FILE and SYNC_PAUSE_JOURNAL may only be set by Environment= in the unit; remove every SYNC_PAUSE_ line from that file"
      elif [[ "$rc" != 1 ]]; then
        odd="EnvironmentFile $f cannot be read (grep exit $rc)"
      fi
    done <<<"$UNIT_PROP"
  fi
  for kv in UnsetEnvironment PassEnvironment; do
    if ! unit_prop "$kv"; then
      odd="could not read $kv of $SERVICE from systemd"
    elif [[ "$UNIT_PROP" == *SYNC_PAUSE_* ]]; then
      odd="$kv= names SYNC_PAUSE_ ($(printf '%s' "$UNIT_PROP" | tr ' ' '\n' | grep -F SYNC_PAUSE_ | paste -sd ' '))"
    fi
  done
  if ! out="$(svc show-environment 2>/dev/null)"; then
    odd="could not read the service manager's environment (systemctl show-environment)"
  elif [[ "$out" == *SYNC_PAUSE_* ]]; then
    odd="the service manager's environment has $(printf '%s\n' "$out" | grep -F SYNC_PAUSE_ | cut -d = -f 1 | paste -sd ' ') (every unit inherits it: systemctl unset-environment it)"
  fi
  if [[ -n "$rel" ]]; then
    for f in .env .env.production .env.local .env.production.local; do
      f="$rel/$f"
      [[ -e "$f" ]] || continue
      rc=0
      LC_ALL=C grep -aqF -- SYNC_PAUSE_ "$f" 2>/dev/null || rc=$?
      if [[ "$rc" == 0 ]]; then
        odd="$f contains SYNC_PAUSE_ (next start loads it)"
      elif [[ "$rc" != 1 ]]; then
        odd="$f cannot be read (grep exit $rc; next start loads it)"
      fi
    done
  fi
  if [[ -n "$odd" ]]; then
    GATE_REASON="the environment $SERVICE starts with cannot be checked: $odd"
  elif [[ "$flag_set" == 0 ]]; then
    GATE_REASON="$SERVICE would start with its sync gate off (SYNC_PAUSE_FILE is not set in its Environment=)"
  elif [[ -z "$flag" ]]; then
    GATE_REASON="$SERVICE would start with its sync gate off (Environment=SYNC_PAUSE_FILE= is set but empty)"
  elif [[ "$journal_set" == 0 ]]; then
    GATE_REASON="SYNC_PAUSE_JOURNAL is not set in the Environment= of $SERVICE (it must be set explicitly: Environment=SYNC_PAUSE_JOURNAL=$JOURNAL)"
  elif [[ -z "$journal" ]]; then
    GATE_REASON="$SERVICE would start with Environment=SYNC_PAUSE_JOURNAL= set but empty (set it to $JOURNAL)"
  elif [[ "$flag" != "$SYNC_PAUSE_FILE" ]]; then
    GATE_REASON="$SERVICE would start with its sync gate on another flag (Environment=SYNC_PAUSE_FILE=$flag, not $SYNC_PAUSE_FILE)"
  elif [[ "$journal" != "$JOURNAL" ]]; then
    GATE_REASON="$SERVICE would start with its sync gate on another journal (Environment=SYNC_PAUSE_JOURNAL=$journal, not $JOURNAL)"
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

# Restart watch: the unit's NRestarts right before the start (start_app), and its MainPID
# and NRestarts right after it, with the boot id. Restart= brings a crashed release back
# within RestartSec, possibly between two probes or before the first read; any change
# before the release counts as verified means it crashed (or was restarted) and fails the
# verification. A stopped unit with NRestarts above 0 (a stop during a crash loop's
# RestartSec wait keeps the count, and so does the next start) is reset-failed first.
# Right after the start NRestarts must then be 0, or, for a start of a process already
# running, unchanged with the same MainPID:
# anything else is a restart between the start and the first read, or cannot be told from
# one. No baseline (systemd did not report the values, or no running MainPID right after
# the start) fails it too. While the journal exists the baseline (with the pre-start count)
# is also written into it: a resume in the same boot compares the unit against it before
# it does anything and rolls back when it is missing or incomplete (resume_baseline_ok);
# after a reboot the resume's own start sets a new one.
START_MAINPID="" START_NRESTARTS="" START_PRESTART="" PRESTART_PID="" PRESTART_NR="" RECORD_REASON=""
unit_pid_restarts() { # prints "MAINPID NRESTARTS"; 1 when systemd does not report both
  local pid nr
  pid="$(svc show -p MainPID --value "$SERVICE" 2>/dev/null)" || return 1
  nr="$(svc show -p NRestarts --value "$SERVICE" 2>/dev/null)" || return 1
  [[ "$pid" =~ ^[0-9]+$ && "$nr" =~ ^[0-9]+$ ]] || return 1
  echo "$pid $nr"
}
restart_watch_prestart() { # right before the start; empty values when systemd does not report them
  local v
  PRESTART_PID="" PRESTART_NR=""
  v="$(unit_pid_restarts)" || return 0
  PRESTART_PID="${v% *}" PRESTART_NR="${v#* }"
}
restart_watch_record() { # 1 (and no baseline) when there is none to trust (see above)
  local v
  START_MAINPID="" START_NRESTARTS="" START_PRESTART=""
  RECORD_REASON="could not read NRestarts of $SERVICE from systemd right before the start"
  [[ -n "$PRESTART_NR" ]] || return 1
  RECORD_REASON="could not read MainPID and NRestarts of $SERVICE from systemd right after the start"
  v="$(unit_pid_restarts)" || return 1
  RECORD_REASON="$SERVICE had no running MainPID right after the start (MainPID ${v% *}, NRestarts ${v#* })"
  [[ "${v% *}" != 0 ]] || return 1
  if [[ "${v#* }" != 0 && ! ("${v#* }" == "$PRESTART_NR" && "${v% *}" == "$PRESTART_PID") ]]; then
    RECORD_REASON="$SERVICE restarted between the start and the first read of its restart count (NRestarts $PRESTART_NR before the start, ${v#* } after it; MainPID ${PRESTART_PID} -> ${v% *}): it crashed or was restarted"
    return 1
  fi
  START_MAINPID="${v% *}" START_NRESTARTS="${v#* }" START_PRESTART="$PRESTART_NR" RECORD_REASON=""
}
restart_watch_ok() { # sets VERIFY_REASON when the app restarted since the start
  local v
  if [[ -z "$START_MAINPID" ]]; then
    VERIFY_REASON="no restart watch baseline: ${RECORD_REASON:-the start recorded none} (needed to see a crash restart)"
    return 1
  fi
  if ! v="$(unit_pid_restarts)"; then
    VERIFY_REASON="could not read MainPID and NRestarts of $SERVICE from systemd (needed to see a crash restart)"
    return 1
  fi
  if [[ "$v" != "$START_MAINPID $START_NRESTARTS" ]]; then
    if [[ "${v% *}" == 0 ]]; then
      VERIFY_REASON="$SERVICE stopped running while it was being verified (MainPID ${START_MAINPID} -> none, NRestarts ${START_NRESTARTS} -> ${v#* }): it crashed or was stopped"
    else
      VERIFY_REASON="$SERVICE restarted while it was being verified (MainPID ${START_MAINPID} -> ${v% *}, NRestarts ${START_NRESTARTS} -> ${v#* }): it crashed or was restarted"
    fi
    return 1
  fi
}

# Verify release $1: a healthy answer within VERIFY_TIMEOUT, then VERIFY_PROBES healthy
# answers in a row, VERIFY_PROBE_INTERVAL apart, all from the process start_app started
# (no crash restart in between: restart watch). With $2 = gate (the release an update
# switches to, from 1.3.0 on) every answer must also report the sync gate on our flag and
# journal, paused. VERIFY_REASON says why on failure.
verify_release() {
  local tag="$1" gate=0 deadline n
  if [[ "${2:-}" == gate ]] && ver_ge "$tag" "$FIRST_VERSIONED_TAG"; then gate=1; fi
  deadline=$((SECONDS + VERIFY_TIMEOUT))
  VERIFY_REASON=""
  while :; do
    touch_flags
    probe
    restart_watch_ok || return 1
    if probe_healthy; then
      version_matches "$tag" || return 1
      if ((gate)) && ! gate_matches paused; then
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
    restart_watch_ok || return 1
    if ! probe_healthy; then
      VERIFY_REASON="health probe $n/$VERIFY_PROBES failed after a healthy answer ($(probe_desc)): not staying up"
      return 1
    fi
    version_matches "$tag" || return 1
    if ((gate)) && ! gate_matches paused; then
      VERIFY_REASON="$GATE_REASON: syncs are not paused"
      return 1
    fi
    log "health: probe $n/$VERIFY_PROBES: $(probe_desc)"
  done
  # Once more after the last probe: still the process that was started.
  restart_watch_ok || return 1
  return 0
}

# --- Start permit (UPDATER_START_FLAG, /run/price-checker/updater-start) ---------------
# While the switch journal exists, the app unit's ExecCondition= (run as root) lets a
# start through only when:
#   (a) there is no journal; or
#   (b) the permit names a live process, by PID and start time (field 22 of
#       /proc/PID/stat), with $OPS_BIN/auto-update.sh as one exact argument of its
#       command line: the run holding the deploy lock, which wrote it; or
#   (c) the permit is a hold permit (HELD_JOURNAL_SHA256) and the journal's sha256 is
#       still that value: the updater stopped deliberately and left the app running.
# Anything else, including an unreadable shared/state, skips the start. Only the run
# holding the lock writes the permit: before its starts (start_app), and when it resumes
# a journal (it takes over a permit left by a hold). It stays while that run owns the
# switch (a crash restart during a verification fails it: see "Restart watch");
# stop_service removes it (and writes it again when the stop fails, the app still
# running), journal_clear once the journal's removal is on disk, and so does the exit,
# unless the run leaves a hold with the app running: then it becomes a hold permit for
# that exact journal state (hold_prepare), so crash restarts keep working. A run that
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
# A hold with the app running: a hold permit for the journal exactly as it is now, so the
# unit's Restart= keeps working (not across a reboot). 1 when there is nothing to hold for
# or it cannot be written.
HOLD_PERMIT=0
permit_hold() {
  local h tmp="$START_FLAG.tmp-$$"
  [[ "$DRY_RUN" == 0 && -e "$JOURNAL" ]] && app_running || return 1
  h="$(sha256sum -- "$JOURNAL" 2>/dev/null | cut -c 1-64)"
  if [[ "$h" =~ ^[0-9a-f]{64}$ ]] && {
    mkdir -p -- "$(dirname -- "$START_FLAG")" &&
      printf 'PID=\nSTART=\nTO=%s\nPHASE=%s\nHELD_JOURNAL_SHA256=%s\nWRITTEN=%s\n' "$J_TO" "$J_PHASE" "$h" "$(date '+%F %T %z')" >"$tmp" &&
      chmod 644 -- "$tmp" && mv -f -- "$tmp" "$START_FLAG"
  } 2>/dev/null; then
    HOLD_PERMIT=1 PERMIT_OWNED=0
    log "held with $SERVICE running: $START_FLAG lets the unit restart it after a crash while the journal stays as it is"
    return 0
  fi
  rm -f -- "$tmp" 2>/dev/null || true
  log "WARNING: could not write the hold permit $START_FLAG"
  return 1
}
# shellcheck disable=SC2317 # called from the EXIT trap
permit_on_exit() {
  if [[ "$HOLD_EXIT" == 1 && "$HOLD_PERMIT" == 1 ]]; then return 0; fi
  permit_mine || return 0
  if [[ "$HOLD_EXIT" == 1 ]] && permit_hold; then return 0; fi
  permit_remove
}
# Before a hold's alert: the hold permit when the app is left running, and HOLD_NOTE, what
# the hold means for the app (said as it is: a permit that could not be written means no
# crash restart).
hold_prepare() {
  if [[ ! -e "$JOURNAL" ]]; then
    # The journal is gone (its removal could not be flushed): nothing gates the app.
    if app_running; then HOLD_NOTE="${SERVICE} is left running"; else HOLD_NOTE="${SERVICE} is left stopped"; fi
  elif app_running; then
    if permit_hold; then
      HOLD_NOTE="${SERVICE} is left running; systemd restarts it after a crash while the journal stays as it is, but not after a reboot (it then stays down until --resume)"
    else
      HOLD_NOTE="${SERVICE} is left running, but the hold permit ${START_FLAG} could not be written: after a crash or a reboot it stays down until --resume"
    fi
  else
    HOLD_NOTE="${SERVICE} is left stopped; nothing starts it (not a manual start, not a reboot) until --resume"
  fi
}

journal_note() { # for the alerts: is the journal there (and syncs paused)?
  if [[ -e "$JOURNAL" ]]; then
    echo "The journal ${JOURNAL} is kept (syncs stay paused while it exists)."
  else
    echo "The journal ${JOURNAL} was removed, but the removal may not be on disk: after a power cut it may come back (and the boot-time resume would act on it again)."
  fi
}

# Stop the service and confirm it is no longer active. The permit goes first; when the
# stop fails (the app may still run) it is written again, so a crash restart is not
# blocked while the caller retries or holds (a hold turns it into a hold permit).
stop_service() {
  permit_remove
  if svc stop "$SERVICE" && ! svc is-active --quiet "$SERVICE"; then
    J_MAINPID="" J_NRESTARTS="" J_PRESTART="" # no start to watch any more (written with the next phase)
    return 0
  fi
  log "WARNING: could not stop $SERVICE (or it is still active)"
  permit_write || true
  return 1
}
# Start the service with this run's permit (see above). A start the unit's ExecCondition=
# skipped also returns 0: the unit must be active (or restarting) afterwards, or the start
# failed. Health is judged by the verification that follows, which also watches MainPID
# and NRestarts as recorded here (restart watch).
start_app() {
  START_MAINPID="" START_NRESTARTS="" START_PRESTART="" RECORD_REASON="systemctl start failed"
  permit_write || log "WARNING: the unit's ExecCondition= may skip this start"
  restart_watch_prestart
  # A stop that lands in a crash loop's RestartSec wait leaves NRestarts as it was, and
  # the next start keeps it: clear it first, so the start begins at 0.
  if [[ "$PRESTART_PID" == 0 && -n "$PRESTART_NR" && "$PRESTART_NR" != 0 ]]; then
    log "$SERVICE is stopped with NRestarts $PRESTART_NR (left by a crash loop): systemctl reset-failed before the start"
    svc reset-failed "$SERVICE" 2>/dev/null || true
    restart_watch_prestart
    if [[ "$PRESTART_NR" != 0 ]]; then
      RECORD_REASON="NRestarts of $SERVICE is ${PRESTART_NR:-unreadable} after systemctl reset-failed, not 0"
      log "ERROR: $RECORD_REASON; not starting it"
      return 1
    fi
  fi
  svc start "$SERVICE" || return 1
  restart_watch_record || log "WARNING: $RECORD_REASON; its verification fails"
  # The baseline goes into the journal (same phase), for a resume in this boot. For the
  # release an update starts (started, verified) a baseline that is not on disk fails
  # the verification: a resume could not tell whether it restarted in between.
  if [[ -e "$JOURNAL" && -n "$J_PHASE" ]]; then
    J_MAINPID="$START_MAINPID" J_NRESTARTS="$START_NRESTARTS" J_PRESTART="$START_PRESTART"
    if [[ "$J_KIND" == update && ("$J_PHASE" == started || "$J_PHASE" == verified) ]] &&
      { [[ -z "$CUR_BOOT_ID" ]] || ! journal_write "$J_PHASE"; }; then
      RECORD_REASON="could not write the restart watch baseline (with the boot id) into the switch journal"
      START_MAINPID="" START_NRESTARTS="" START_PRESTART=""
    elif [[ "$J_KIND" != update || ("$J_PHASE" != started && "$J_PHASE" != verified) ]]; then
      journal_write "$J_PHASE" || log "WARNING: could not write the restart watch baseline into the switch journal"
    fi
    crash_point baseline
  fi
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
  hold_prepare
  send "[${ALERT_NAME}] URGENT: update ${FROM} → ${TO} stopped half way: $1. current -> $(release_of "$CURRENT_LINK"); ${HOLD_NOTE}. Syncs stay paused while ${JOURNAL} exists. Fix the cause (disk full?), then run: sudo ${OPS_BIN}/auto-update.sh --resume. Log: $(log_tail 8)" \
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
  local note="restarted on ${FROM}" rc=1
  stop_service || log "WARNING: could not stop $SERVICE"
  # current back on FROM, on disk, before the journal can go: otherwise a power cut could
  # bring back a link to TO with no journal, and TO would start unverified at boot.
  point_link "$CURRENT_LINK" "$FROM" || hold_switch "$1; then: $POINT_REASON"
  start_app || true
  if ! verify_release "$FROM"; then
    note="restarted on ${FROM} but NOT healthy: ${VERIFY_REASON}"
    rc=2
  fi
  sync_pause_clear
  if ! journal_clear; then
    note="${note}; ${JOURNAL_CLEAR_REASON}"
    rc=2
  elif [[ "$RESUMING" == 0 ]]; then
    # Only once no journal can refer to it any more.
    as_app rm -f -- "$PRE_COPY" "$PRE_COPY-journal" "$PRE_COPY-wal" "$PRE_COPY-shm" 2>/dev/null || true
  fi
  clear_flag
  if ((rc == 2)); then
    send "[${ALERT_NAME}] URGENT: update to ${TO} aborted: $1 (${note}). Needs a human. Log: $(log_tail 8)" \
      "Price checker update aborted" "rotating_light" "urgent"
  else
    send "[${ALERT_NAME}] Update to ${TO} aborted: $1 (${note}). Log: $(log_tail 8)" \
      "Price checker update aborted" "warning" "high"
    # Resolved: FROM verified healthy and the journal's removal is on disk (rc 1 only
    # then). Reported above; for --resume not a failed resume.
    RESOLVED_EXIT=1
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
  # The build took a while: the start gate (unit files, D-Bus, no reload pending) and the
  # sync gate the unit gives the next start (with the built release's .env files) are
  # checked again, right before anything is journalled or stopped.
  start_gate_ok || preflight_fail units-switch "the app unit $SERVICE has no current start gate ($GATE_UNIT_REASON); $START_GATE_FIX; $RELEASES/$TO is built but was not switched to"
  unit_gate_matches "$RELEASES/$TO" || preflight_fail sync-gate-switch "$GATE_REASON; syncs would not be paused while $TO is verified ($GATE_FIX); $RELEASES/$TO is built but was not switched to"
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
  point_link "$CURRENT_LINK" "$TO" || abort_before_switch "$POINT_REASON"
  crash_point linked
  start_and_verify
}

start_and_verify() { # current is on TO, the service is stopped
  # Never start TO with a sync gate that is off or watches other paths (the unit's
  # environment may have changed since the preflight): it would take syncs a rollback loses.
  if ! unit_gate_matches "$RELEASES/$TO"; then
    J_REASON="not started: $GATE_REASON"
    log "ERROR: $TO $J_REASON"
    rollback_update
    return 0
  fi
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
  journal_clear || hold_switch "$JOURNAL_CLEAR_REASON ($TO is committed and running)"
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
  hold_prepare
  send "[${ALERT_NAME}] URGENT: update to ${TO} failed (${J_REASON}) and the rollback to ${FROM} failed: $1; ${db_note}; ${HOLD_NOTE}. $(journal_note) Fix the cause, then run: sudo ${OPS_BIN}/auto-update.sh --rollback (resumes the rollback). Log: $(log_tail 10)" \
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
  point_link "$CURRENT_LINK" "$FROM" || rollback_fail "$POINT_REASON"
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
  if ! journal_clear; then
    [[ ! -e "$JOURNAL" && ! -L "$JOURNAL" ]] ||
      rollback_fail "$JOURNAL_CLEAR_REASON (the rollback itself finished: $FROM runs on the restored database)"
    # The rollback is finished and the journal is gone, only its removal may not be on
    # disk: nothing for --rollback to resume (it would roll back $FROM itself).
    log "ERROR: rolled back to $FROM, but: $JOURNAL_CLEAR_REASON"
    clear_flag
    send "[${ALERT_NAME}] URGENT: update to ${TO} failed (${J_REASON}) and was rolled back: ${FROM} runs on the restored database, but ${JOURNAL_CLEAR_REASON}. Check the disk. Do NOT run --rollback: the rollback is finished (it would roll back ${FROM} as well). After a power cut the journal may come back; the boot-time resume then finishes the rollback again. Failed database files: ${J_ASIDE}. Log: $(log_tail 10)" \
      "Price checker rolled back, disk problem" "rotating_light" "urgent"
    finish_exit 2
  fi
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
    journal_clear || true
    clear_flag
    send "[${ALERT_NAME}] URGENT: rollback ${FROM} → ${TO}: could not stop ${SERVICE} (current -> $(release_of "$CURRENT_LINK"))${JOURNAL_CLEAR_REASON:+; $JOURNAL_CLEAR_REASON}. Needs a human." \
      "Price checker rollback FAILED" "rotating_light" "urgent"
    log "ERROR: could not stop $SERVICE; current -> $(release_of "$CURRENT_LINK")"
    finish_exit 2
  fi
  crash_point stopped
  if ! point_link "$CURRENT_LINK" "$TO"; then
    if [[ "$(release_of "$CURRENT_LINK")" == "$TO" ]]; then
      # current moved but the move may not be on disk (a power cut could bring back FROM):
      # hold. The journal and the permit stay (syncs stay paused; a rerun or the boot-time
      # resume does the rollback again); the app is started on TO meanwhile.
      start_app || true
      log "ERROR: rollback ${FROM} -> ${TO}: $POINT_REASON; the journal $JOURNAL is kept"
      clear_flag
      hold_prepare
      send "[${ALERT_NAME}] URGENT: rollback ${how} ${FROM} → ${TO} is on hold: ${POINT_REASON}. ${HOLD_NOTE}. Syncs stay paused while ${JOURNAL} exists. Fix the cause (disk?), then run: sudo ${OPS_BIN}/auto-update.sh --resume" \
        "Price checker rollback on hold" "rotating_light" "urgent"
      finish_exit 2
    fi
    start_app || true
    sync_pause_clear
    journal_clear || true
    clear_flag
    send "[${ALERT_NAME}] URGENT: rollback ${FROM} → ${TO}: ${POINT_REASON}; restarted on $(release_of "$CURRENT_LINK")${JOURNAL_CLEAR_REASON:+; $JOURNAL_CLEAR_REASON}. Needs a human." \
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
    hold_prepare
    send "[${ALERT_NAME}] URGENT: rollback ${how} ${FROM} → ${TO} is not healthy (${VERIFY_REASON}); ${HOLD_NOTE}. Syncs stay paused while ${JOURNAL} exists. Fix the cause, then run: sudo ${OPS_BIN}/auto-update.sh --resume" \
      "Price checker rollback FAILED" "rotating_light" "urgent"
    finish_exit 2
  fi
  sync_pause_clear
  if ! journal_clear; then
    log "ERROR: rolled back ${how} to $TO, but: $JOURNAL_CLEAR_REASON"
    clear_flag
    hold_prepare
    send "[${ALERT_NAME}] URGENT: rolled back ${how} ${FROM} → ${TO} (healthy), but: ${JOURNAL_CLEAR_REASON}. ${HOLD_NOTE}. $(journal_note) Fix the cause (disk?), then run: sudo ${OPS_BIN}/auto-update.sh --resume" \
      "Price checker rollback on hold" "rotating_light" "urgent"
    finish_exit 2
  fi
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
  RESOLVED_EXIT=1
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
  if ! unit_gate_matches "$RELEASES/$TO"; then
    J_REASON="$TO was verified before the interruption but is not started again: $GATE_REASON"
    log "ERROR: $J_REASON"
    rollback_update
    return 0
  fi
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
    point_link "$CURRENT_LINK" "$TO" || hold_switch "could not point $CURRENT_LINK back at the committed $TO: $POINT_REASON"
  fi
  start_app || hold_switch "systemctl start $SERVICE failed on the committed $TO"
  verify_release "$TO" || hold_switch "the committed $TO is not healthy ($VERIFY_REASON); a committed release is never rolled back automatically"
  commit_update
}

# TO was started by the interrupted run (phase started or verified): in the same boot, the
# unit must still run the process that start started (the journal's baseline: MainPID and
# NRestarts unchanged). A crash restart or a stop in between fails the release, and so does
# a missing or incomplete baseline (the run died before it was on disk), whatever runs
# now, or no way to tell: ambiguity rolls back, it never commits. After a reboot there is
# nothing to compare: the resume's own start sets a new baseline. BASELINE_REASON says why
# not.
resume_baseline_ok() {
  local v
  BASELINE_REASON=""
  if [[ -z "$CUR_BOOT_ID" || -z "$J_BOOT_ID" ]]; then
    BASELINE_REASON="the boot id of this run or of the interrupted one is unknown, so it is unknown whether $TO restarted since the interrupted run started it"
    return 1
  fi
  if [[ "$J_BOOT_ID" != "$CUR_BOOT_ID" ]]; then
    log "booted since the interrupted run: $TO is started again and that start is watched"
    return 0
  fi
  if ! v="$(unit_pid_restarts)"; then
    BASELINE_REASON="could not read MainPID and NRestarts of $SERVICE from systemd to compare with the interrupted run's restart watch baseline"
    return 1
  fi
  if [[ -z "$J_MAINPID" || -z "$J_NRESTARTS" || -z "$J_PRESTART" ]] ||
    [[ "$J_NRESTARTS" != 0 && "$J_NRESTARTS" != "$J_PRESTART" ]]; then
    BASELINE_REASON="the interrupted run left no complete restart watch baseline for $TO (phase $J_PHASE; MainPID ${J_MAINPID:-none}, NRestarts ${J_NRESTARTS:-none}, ${J_PRESTART:-none} before its start; now MainPID ${v% *}, NRestarts ${v#* }): it is unknown whether it crashed or restarted since"
    return 1
  fi
  if [[ "$v" != "$J_MAINPID $J_NRESTARTS" ]]; then
    BASELINE_REASON="$SERVICE stopped or restarted since the interrupted run started $TO (MainPID $J_MAINPID -> ${v% *}, NRestarts $J_NRESTARTS -> ${v#* }): it crashed or was restarted"
    return 1
  fi
  log "restart watch: $SERVICE still runs the process the interrupted run started (MainPID $J_MAINPID, NRestarts $J_NRESTARTS)"
  return 0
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
  elif [[ "$direction" == forward ]] && ((rank == $(phase_rank started) || rank == $(phase_rank verified))) &&
    ! resume_baseline_ok; then
    J_REASON="$BASELINE_REASON"
    log "ERROR: $J_REASON"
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
      J_REASON="while resuming: $POINT_REASON"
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
  # Rolled back in full (reported as such): exit 1, but not a failed resume.
  [[ "$UPDATE_RESULT" != rolledback ]] || RESOLVED_EXIT=1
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
    # Marked only once delivered: otherwise the next run announces it again.
    if [[ "$SEND_RC" == 0 ]]; then
      echo "$TO" >"$NOTIFIED_FILE" 2>/dev/null || log "WARNING: could not write $NOTIFIED_FILE"
    fi
  fi
  exit 0
fi

# --- Preflight -----------------------------------------------------------------------
preflight_fail() { # KEY MESSAGE (keys ending in -switch: the recheck after the build)
  local stage=preflight
  [[ "$1" == *-switch ]] && stage="post-build recheck"
  log "ERROR: $stage: $2"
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
  # at: only a listing that succeeded counts, before and after the removal; a failed atq
  # (spool unreadable, broken install) proves nothing and fails the build.
  if command -v atq >/dev/null 2>&1; then
    local listing
    if ! listing="$(atq 2>/dev/null)"; then
      JOBS_LEFT="${JOBS_LEFT:+$JOBS_LEFT and }possibly at jobs (atq failed, so they could not be listed)"
    else
      for j in $(printf '%s\n' "$listing" | awk -v u="$BUILD_USER" '$NF == u {print $1}'); do atrm "$j" 2>/dev/null || true; done
      if ! listing="$(atq 2>/dev/null)"; then
        JOBS_LEFT="${JOBS_LEFT:+$JOBS_LEFT and }possibly at jobs (atq failed after the removal)"
      elif [[ -n "$(printf '%s\n' "$listing" | awk -v u="$BUILD_USER" '$NF == u')" ]]; then
        JOBS_LEFT="${JOBS_LEFT:+$JOBS_LEFT and }its at jobs"
      fi
    fi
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
# The resume unit must be enabled for boot, persistently: "enabled" with its link in
# multi-user.target.wants (not enabled-runtime, static, linked, ...).
resume_state="$(svc is-enabled "$RESUME_UNIT.service" 2>/dev/null | head -n 1 || true)"
if [[ "$resume_state" != enabled || ! -L "$SYSTEMD_DIR/multi-user.target.wants/$RESUME_UNIT.service" ]]; then
  preflight_fail units "$RESUME_UNIT.service is not enabled for boot (systemctl is-enabled: ${resume_state:-unknown}; $SYSTEMD_DIR/multi-user.target.wants/$RESUME_UNIT.service $([[ -L "$SYSTEMD_DIR/multi-user.target.wants/$RESUME_UNIT.service" ]] && echo exists || echo 'is missing')): sudo systemctl enable $RESUME_UNIT; see deploy/$RESUME_UNIT.service.example"
fi
# The app's start gate: exactly one ExecCondition= in effect, and it is exactly this
# updater's gate: "ExecCondition=+/bin/sh -c '<script>'" alone on one physical line, byte
# for byte, where <script> is START_GATE_TEMPLATE with our state, journal, permit and
# updater paths, so a gate that watches a lookalike path (switch-in-progress.bak), splits
# the script into several arguments, is built from continued lines or was edited in any
# way is refused. Three views must agree:
#  - systemd has no reload pending (NeedDaemonReload=no), so what it loaded is what the
#    files say;
#  - the unit files: FragmentPath, then each of DropInPaths, read directly in systemd's
#    order, as systemd parses them (gate_unit_lines);
#  - the drop-ins on disk, in every unit directory, are the loaded DropInPaths
#    (dropins_current): one in a directory created since the last reload is not loaded;
#  - what systemd has loaded, read over D-Bus as structured data (loaded_gate_ok): one
#    ExecConditionEx entry, /bin/sh as root ("+": flags exactly privileged) with argv
#    exactly /bin/sh, -c, <script>. This one is authoritative: NeedDaemonReload compares
#    mtimes (a drop-in restored with cp -a keeps its old one) and systemctl show joins argv
#    with blanks, so neither sees a stale gate whose script is split into arguments.
# GATE_UNIT_REASON says why not.
# gate_unit_lines: the ExecCondition= lines in effect, per file as systemd parses it: a
# UTF-8 BOM at the start of a file dropped; a comment line (# or ;) skipped, also inside a
# continued line; a line ending in an odd number of backslashes continued, its last
# backslash turned into a blank; a blank line, or the end of the file, ends a continued
# line; only [Service] counts; "ExecCondition=" (empty) resets the list. Sets GATE_LINES:
# per line in effect, its physical line, or "" when it is made of several (continued).
# 1 and GATE_UNIT_REASON when a file cannot be read that way.
gate_unit_line() { # LOGICAL PHYSICAL; uses gate_unit_lines' sect
  local l="$1" key val w=$' \t'
  l="${l#"${l%%[!"$w"]*}"}"
  l="${l%"${l##*[!"$w"]}"}"
  case "$l" in
    "" | [#\;]*) ;;
    \[*) sect="${l#\[}" sect="${sect%\]}" ;;
    .include*) GATE_UNIT_REASON="a unit file uses .include" ;;
    *=*)
      [[ "$sect" == Service ]] || return 0
      key="${l%%=*}" val="${l#*=}"
      key="${key%"${key##*[!"$w"]}"}"
      val="${val#"${val%%[!"$w"]*}"}"
      [[ "$key" == ExecCondition ]] || return 0
      if [[ -z "$val" ]]; then GATE_LINES=(); else GATE_LINES+=("$2"); fi
      ;;
  esac
}
# unit_files: FragmentPath (UNIT_FRAGMENT) and DropInPaths (UNIT_DROPINS) as systemd has
# them loaded; 1 and GATE_UNIT_REASON when either cannot be read or parsed (a fragment that
# is not one absolute path, a drop-in that is not an absolute path ending in .conf).
unit_files() {
  local f
  UNIT_FRAGMENT="" UNIT_DROPINS=()
  if ! unit_prop FragmentPath; then
    GATE_UNIT_REASON="could not read FragmentPath of $SERVICE from systemd"
    return 1
  fi
  if [[ "$UNIT_PROP" != /* || "$UNIT_PROP" == *$'\n'* ]]; then
    GATE_UNIT_REASON="systemd reports no usable FragmentPath for $SERVICE ('$UNIT_PROP')"
    return 1
  fi
  UNIT_FRAGMENT="$UNIT_PROP"
  if ! unit_prop DropInPaths; then
    GATE_UNIT_REASON="could not read DropInPaths of $SERVICE from systemd"
    return 1
  fi
  read -ra UNIT_DROPINS <<<"$UNIT_PROP"
  for f in ${UNIT_DROPINS[@]+"${UNIT_DROPINS[@]}"}; do
    if [[ "$f" != /*.conf ]]; then
      GATE_UNIT_REASON="systemd reports DropInPaths for $SERVICE that cannot be parsed ('$UNIT_PROP')"
      return 1
    fi
  done
  if [[ "$UNIT_PROP" == *$'\n'* ]]; then
    GATE_UNIT_REASON="systemd reports DropInPaths for $SERVICE that cannot be parsed (several lines)"
    return 1
  fi
}
# The *.conf drop-ins on disk for the unit, as systemd would find them on a daemon-reload:
# in <dir>/<unit>.service.d/, <dir>/<prefix>-.service.d/ (the unit name cut at each dash)
# and <dir>/service.d/ of each unit directory ($SYSTEMD_DIR stands for /etc/systemd/system;
# /lib/systemd/system too unless /lib is a link), the first of a name in that order
# winning, a link to /dev/null masking it. They must be exactly the loaded DropInPaths:
# systemd caches which directories exist, so a drop-in in a directory created since the
# last reload is not seen by NeedDaemonReload, and not loaded. 1 and GATE_UNIT_REASON when not.
dropins_current() {
  local d f b name pre unit="${SERVICE%.service}" disk loaded
  local -a roots=(/etc/systemd/system.control /run/systemd/system.control /run/systemd/transient
    /run/systemd/generator.early "$SYSTEMD_DIR" /etc/systemd/system.attached /run/systemd/system
    /run/systemd/system.attached /run/systemd/generator /usr/local/lib/systemd/system /usr/lib/systemd/system)
  local -a names=("$unit.service.d") found=()
  local -A seen=()
  [[ -L /lib ]] || roots+=(/lib/systemd/system)
  roots+=(/run/systemd/generator.late)
  pre="$unit"
  while [[ "$pre" == *-* ]]; do
    pre="${pre%-*}"
    names+=("$pre-.service.d")
  done
  names+=(service.d)
  for name in "${names[@]}"; do
    for d in "${roots[@]}"; do
      [[ -d "$d/$name" ]] || continue
      for f in "$d/$name"/*.conf; do
        [[ -e "$f" || -L "$f" ]] || continue
        b="${f##*/}"
        [[ -z "${seen[$b]:-}" ]] || continue
        seen[$b]=1
        [[ -L "$f" && "$(readlink -- "$f")" == /dev/null ]] && continue
        found+=("$f")
      done
    done
  done
  disk="$(printf '%s\n' ${found[@]+"${found[@]}"} | sort | paste -sd ' ')"
  loaded="$(printf '%s\n' ${UNIT_DROPINS[@]+"${UNIT_DROPINS[@]}"} | sort | paste -sd ' ')"
  if [[ "$disk" != "$loaded" ]]; then
    GATE_UNIT_REASON="its drop-ins on disk (${disk:-none}) are not the ones systemd has loaded (${loaded:-none}): run systemctl daemon-reload"
    return 1
  fi
}
gate_unit_lines() {
  local f raw t acc phys n sect first bs w=$' \t'
  GATE_LINES=() GATE_UNIT_REASON=""
  for f in "$UNIT_FRAGMENT" ${UNIT_DROPINS[@]+"${UNIT_DROPINS[@]}"}; do
    if [[ ! -f "$f" || ! -r "$f" ]]; then
      GATE_UNIT_REASON="its unit file $f cannot be read"
      return 1
    fi
    if LC_ALL=C grep -aq $'\r' -- "$f" || [[ "$(tr -d '\000' <"$f" | wc -c)" != "$(wc -c <"$f")" ]]; then
      GATE_UNIT_REASON="its unit file $f contains a carriage return or a NUL byte (systemd ends a line there)"
      return 1
    fi
    acc="" phys="" n=0 sect="" first=1
    while IFS= read -r raw || [[ -n "$raw" ]]; do
      if ((first)); then raw="${raw#$'\xef\xbb\xbf'}" first=0; fi
      t="${raw#"${raw%%[!"$w"]*}"}"
      [[ "$t" == [#\;]* ]] && continue
      acc+="$raw" n=$((n + 1))
      if ((n == 1)); then phys="$raw"; else phys=""; fi
      bs="${acc##*[!\\]}"
      if ((${#bs} % 2)); then
        acc="${acc%\\} " phys=""
        continue
      fi
      gate_unit_line "$acc" "$phys"
      acc="" n=0
    done <"$f"
    [[ -z "$acc" ]] || gate_unit_line "$acc" ""
    [[ -z "$GATE_UNIT_REASON" ]] || return 1
  done
}
start_gate_ok() {
  local reload want="$START_GATE_TEMPLATE"
  want="${want//@STATE@/"$SHARED_STATE"}"
  want="${want//@JOURNAL@/"$JOURNAL"}"
  want="${want//@PERMIT@/"$START_FLAG"}"
  want="${want//@UPDATER@/"$OPS_BIN/auto-update.sh"}"
  if ! unit_prop NeedDaemonReload; then
    GATE_UNIT_REASON="could not read NeedDaemonReload of $SERVICE from systemd"
    return 1
  fi
  reload="$UNIT_PROP"
  if [[ "$reload" != no ]]; then
    GATE_UNIT_REASON="systemd reports NeedDaemonReload=${reload:-unknown}: its unit files changed since they were loaded, run systemctl daemon-reload"
    return 1
  fi
  unit_files || return 1
  dropins_current || return 1
  gate_unit_lines || return 1
  if ((${#GATE_LINES[@]} != 1)); then
    GATE_UNIT_REASON="its unit files leave ${#GATE_LINES[@]} ExecCondition= lines in effect, not exactly one"
    return 1
  fi
  if [[ -z "${GATE_LINES[0]}" ]]; then
    GATE_UNIT_REASON="its ExecCondition= is built from continued lines (a line ending in a backslash); it must be one physical line"
    return 1
  fi
  if [[ "${GATE_LINES[0]}" != "ExecCondition=+/bin/sh -c '$want'" ]]; then
    GATE_UNIT_REASON="its ExecCondition= line is not exactly the gate line"
    return 1
  fi
  loaded_gate_ok "$want" || return 1
  GATE_UNIT_REASON=""
}
# What systemd has loaded, read as structured data over D-Bus (busctl get-property
# ExecConditionEx on the unit's object path from LoadUnit). systemctl show joins argv with
# blanks, so a script split into several arguments looks like the gate there, and
# NeedDaemonReload compares mtimes, so a drop-in restored with its old mtime (cp -a) leaves
# such a gate loaded with NeedDaemonReload=no. Required: exactly one entry, path /bin/sh,
# argv exactly 3 elements (/bin/sh, -c, the gate script byte for byte), flags exactly
# privileged ("+"). With jq: the JSON output (busctl --json=short). Without: busctl's plain
# output must be exactly the one line it prints for that entry (strings in double quotes,
# '"' escaped as \"), then the 7 numbers. Any read or parse failure: refused.
loaded_gate_ok() { # WANT; 1 and GATE_UNIT_REASON when not
  local want="$1" unit="$SERVICE" out path verdict esc pre rest num=' -?[0-9]+' jq=0
  local m=org.freedesktop.systemd1
  [[ "$unit" == *.service ]] || unit="$unit.service"
  GATE_UNIT_REASON="systemd has not loaded exactly that gate (D-Bus ExecConditionEx of $unit"
  if [[ "$want" == *[\'\\]* || -n "$(printf '%s' "$want" | LC_ALL=C tr -d ' -~')" ]]; then
    GATE_UNIT_REASON+=": the expected gate has a byte other than printable ASCII, a quote or a backslash, cannot compare it)"
    return 1
  fi
  if ! command -v busctl >/dev/null 2>&1; then
    GATE_UNIT_REASON+=": busctl not found)"
    return 1
  fi
  command -v jq >/dev/null 2>&1 && jq=1
  if ! unit_object_path; then
    GATE_UNIT_REASON+=": could not read its object path with busctl call LoadUnit)"
    return 1
  fi
  path="$UNIT_OBJ"
  if ((jq)); then
    if ! out="$(bus --json=short get-property "$m" "$path" "$m.Service" ExecConditionEx 2>/dev/null)"; then
      GATE_UNIT_REASON+=": busctl get-property failed)"
      return 1
    fi
    # shellcheck disable=SC2016 # jq program, $want is a jq variable
    verdict="$(printf '%s' "$out" | jq -r --arg want "$want" '
      if type != "object" or .type != "a(sasasttttuii)" or (.data | type) != "array" then "not a list of entries"
      elif (.data | length) != 1 then "\(.data | length) entries, not exactly one"
      else .data[0] |
        if type != "array" or length != 10 or (.[1] | type) != "array" or (.[2] | type) != "array" then "a malformed entry"
        elif .[0] != "/bin/sh" then "path is not /bin/sh"
        elif (.[1] | length) != 3 then "\(.[1] | length) arguments, not exactly 3 (/bin/sh, -c, the gate script)"
        elif .[1][0] != "/bin/sh" or .[1][1] != "-c" then "the arguments do not start /bin/sh -c"
        elif .[1][2] != $want then "its script is not the gate script byte for byte"
        elif .[2] != ["privileged"] then "flags \(.[2] | join(",")), not exactly privileged (+)"
        else "ok" end
      end' 2>/dev/null)" || verdict=""
  else
    if ! out="$(bus get-property "$m" "$path" "$m.Service" ExecConditionEx 2>/dev/null)"; then
      GATE_UNIT_REASON+=": busctl get-property failed)"
      return 1
    fi
    esc="${want//\"/\\\"}"
    pre="a(sasasttttuii) 1 \"/bin/sh\" 3 \"/bin/sh\" \"-c\" \"$esc\" 1 \"privileged\""
    rest="${out#"$pre"}"
    if [[ "$out" == "$pre"* && "$rest" =~ ^($num){7}$ ]]; then verdict=ok
    elif [[ "$out" =~ ^a\(sasasttttuii\)\ ([0-9]+)( |$) && "${BASH_REMATCH[1]}" != 1 ]]; then verdict="${BASH_REMATCH[1]} entries, not exactly one"
    else verdict="not exactly /bin/sh -c <the gate script> with flags privileged (+), byte for byte"; fi
  fi
  if [[ "$verdict" != ok ]]; then
    GATE_UNIT_REASON+=": ${verdict:-unreadable})"
    return 1
  fi
}
START_GATE_FIX="it needs exactly one ExecCondition= in effect, run as root (\"+\"), that is the one-line gate of deploy/price-checker.service.example (${START_GATE_MARK%;}) byte for byte, with the paths $SHARED_STATE, $JOURNAL, $START_FLAG and $OPS_BIN/auto-update.sh (an older, edited or extra gate must be replaced or removed, then systemctl daemon-reload)"
start_gate_ok || preflight_fail units "the app unit $SERVICE has no current start gate ($GATE_UNIT_REASON): $START_GATE_FIX"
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
# The sync pause must be in force: in the running app, as it resolved it (it reports the
# gate in /api/health from 1.3.0 on; a release before 1.3.0 reports none), and in the
# environment the unit gives the next start (checked again right before the new release
# starts; its own report, paused, is required while it is verified).
GATE_FIX="set Environment=SYNC_PAUSE_FILE=$SYNC_PAUSE_FILE and Environment=SYNC_PAUSE_JOURNAL=$JOURNAL in the unit, see deploy/price-checker.service.example, and remove every SYNC_PAUSE_ line from .env and other environment files, comments included; docs/on-prem-deployment.md, Syncs during a switch"
if ver_ge "$FROM" "$FIRST_VERSIONED_TAG" || [[ -n "$PROBE_GATE" ]]; then
  gate_matches || preflight_fail sync-gate "$GATE_REASON; syncs would not be paused during the switch ($GATE_FIX)"
fi
unit_gate_matches || preflight_fail sync-gate "$GATE_REASON; syncs would not be paused during the switch ($GATE_FIX)"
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
