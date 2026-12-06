#!/usr/bin/env bash
# One-time conversion of a single-checkout install (/opt/pricechecker is a git checkout
# on a release tag) into the release-directory layout that scripts/auto-update.sh
# manages. Run it once, as root, attended, from a checkout of the release that ships it:
#
#   sudo ./scripts/migrate-to-release-layout.sh --dry-run   # checks only, changes nothing
#   sudo ./scripts/migrate-to-release-layout.sh
#
# What it does (the old checkout is never deleted, only renamed aside):
#   1. refuses unless everything looks as expected (see "Preflight" below), including a
#      backup destination (BACKUP_DIR) outside the app directory
#   2. creates the build user (pricechecker-build: no login, no home, not in the app's
#      group, never root or the app user; listed in /etc/cron.deny and /etc/at.deny, and
#      refused if /etc/cron.allow or /etc/at.allow lists it) and
#      /etc/price-checker/auto-update.conf (repository URL) when missing
#   3. builds the first release from the commit the checkout is on, as the build user,
#      in a staging directory next to it, while the app keeps running (throwaway
#      SQLITE_PATH, per-build npm cache, timeout). The build user cannot read the live
#      checkout (its "other" permissions are removed) or the new shared/. Before root
#      touches the result: no build-user process, crontab or at job may be left, ACLs are
#      stripped, no file may have a hard link outside the tree, the tree is made
#      root-owned, and no path root writes to may be a symlink (else it refuses). Needs
#      fs.protected_hardlinks=1 and setfacl.
#   4. pauses the backup and health-alert timers and syncs (shared/state/sync-paused),
#      stops the app, copies the database (with -wal/-shm), .env and the kiosk logo into
#      shared/, renames the old checkout to /opt/pricechecker.pre-release-<stamp> and the
#      staging directory to /opt/pricechecker
#   5. adds systemd drop-ins (…service.d/10-release-layout.conf) that point the app, backup
#      and health-alert units at the new paths (the app's also keeps it from starting while
#      a release switch journal exists, unless the updater starts it: ExecCondition=),
#      installs price-checker-auto-update.service
#      and price-checker-update-resume.service from deploy/ unless they exist, enables the
#      resume unit (also when it existed: it finishes an interrupted release switch at
#      boot, and the updater refuses to run without it), and starts the app
#   6. checks /api/health (a healthy answer, then VERIFY_PROBES in a row). Any failure from
#      step 4 on (an error, a failed check, Ctrl-C, SIGTERM, SIGHUP) runs one undo that
#      looks at what is on disk: its drop-ins and units removed, daemon-reload, paths
#      renamed back, the old app restarted and checked, timers restored.
#   7. restores the timers, un-pauses syncs and prints how to roll back by hand later
# AUTO_UPDATE=on (in the environment or .env) is refused unless the root config checks
# tag signatures (AUTO_UPDATE_ALLOWED_SIGNERS) or says AUTO_UPDATE_ALLOW_UNSIGNED=1.
# Downtime is the database copy plus one app start and the health probes (about a
# minute). Running it again on a converted install only re-checks it.
#
# Environment (defaults in brackets): APP_BASE [/opt/pricechecker], APP_USER
# [pricechecker], BUILD_USER [pricechecker-build], SERVICE [price-checker], BACKUP_UNIT
# [price-checker-backup], HEALTH_UNIT [price-checker-health-alert], SYSTEMD_DIR
# [/etc/systemd/system], AUTO_UPDATE_CONF [/etc/price-checker/auto-update.conf; its
# AUTO_UPDATE_REPO_URL, default the public GitHub URL, is the repository used],
# HEALTH_URL [http://127.0.0.1:3100/api/health], VERIFY_TIMEOUT [180], VERIFY_PROBES [3],
# VERIFY_PROBE_INTERVAL [20], BUILD_TIMEOUT [2700], MAINTENANCE_FLAG
# [/run/price-checker/maintenance], UPDATER_START_FLAG [/run/price-checker/updater-start],
# CRON_DENY [/etc/cron.deny], AT_DENY [/etc/at.deny], CRON_ALLOW [/etc/cron.allow],
# AT_ALLOW [/etc/at.allow], CRON_SPOOL_DIRS [/var/spool/cron/crontabs /var/spool/cron/tabs
# /var/spool/cron], BUILD_PATH [system PATH].
set -euo pipefail
umask 022

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# Commands run as the app or build user inherit the working directory; one they cannot
# enter (sudo from a home directory) makes find, git and npm fail or warn.
cd /
log() { echo "migrate: $*"; }
die() {
  echo "migrate: REFUSING: $*" >&2
  exit 1
}

DRY_RUN=0
for arg in "$@"; do
  case "$arg" in
    --dry-run) DRY_RUN=1 ;;
    -h | --help)
      sed -n '2,/^set -euo/p' "${BASH_SOURCE[0]}" | sed '$d; s/^# \{0,1\}//'
      exit 0
      ;;
    *) die "unknown argument: $arg (see --help)" ;;
  esac
done

APP_BASE="${APP_BASE:-/opt/pricechecker}"
APP_BASE="${APP_BASE%/}"
APP_USER="${APP_USER:-pricechecker}"
BUILD_USER="${BUILD_USER:-pricechecker-build}"
SERVICE="${SERVICE:-price-checker}"
BACKUP_UNIT="${BACKUP_UNIT:-price-checker-backup}"
HEALTH_UNIT="${HEALTH_UNIT:-price-checker-health-alert}"
SYSTEMD_DIR="${SYSTEMD_DIR:-/etc/systemd/system}"
CONF_FILE="${AUTO_UPDATE_CONF:-/etc/price-checker/auto-update.conf}"
HEALTH_URL="${HEALTH_URL:-http://127.0.0.1:3100/api/health}"
VERIFY_TIMEOUT="${VERIFY_TIMEOUT:-180}"
VERIFY_PROBES="${VERIFY_PROBES:-3}"
VERIFY_PROBE_INTERVAL="${VERIFY_PROBE_INTERVAL:-20}"
BUILD_TIMEOUT="${BUILD_TIMEOUT:-2700}"
MAINTENANCE_FLAG="${MAINTENANCE_FLAG:-/run/price-checker/maintenance}"
UPDATER_START_FLAG="${UPDATER_START_FLAG:-/run/price-checker/updater-start}"
CRON_DENY="${CRON_DENY:-/etc/cron.deny}"
AT_DENY="${AT_DENY:-/etc/at.deny}"
CRON_ALLOW="${CRON_ALLOW:-/etc/cron.allow}"
CRON_SPOOL_DIRS="${CRON_SPOOL_DIRS:-/var/spool/cron/crontabs /var/spool/cron/tabs /var/spool/cron}"
AT_ALLOW="${AT_ALLOW:-/etc/at.allow}"
BUILD_PATH="${BUILD_PATH:-/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin}"
DEFAULT_REPO_URL="https://github.com/gamerg21/pricechecker.git"
FIRST_VERSIONED_TAG="v1.3.0"
DROPIN_NAME="10-release-layout.conf"
UPDATE_UNIT="price-checker-auto-update"
RESUME_UNIT="price-checker-update-resume"
DEPLOY_DIR="$SCRIPT_DIR/../deploy"
TAG_RE='^v(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)$'
STAMP="$(date +%Y%m%d-%H%M%S)"
STAGING="$APP_BASE.release-layout-staging"
LEGACY="$APP_BASE.pre-release-$STAMP"
FAILED="$APP_BASE.failed-release-layout-$STAMP"
STAGING_MARKER=".release-layout-staging"
NONROOT_TEST="${MIGRATE_ALLOW_NON_ROOT:-0}" # tests only: skip chown to root and useradd

for v in VERIFY_TIMEOUT VERIFY_PROBES VERIFY_PROBE_INTERVAL BUILD_TIMEOUT; do
  [[ "${!v}" =~ ^[1-9][0-9]*$ ]] || die "$v must be a positive integer"
done
if [[ "$(id -u)" != 0 && "$NONROOT_TEST" != 1 ]]; then die "run as root (sudo)"; fi
id "$APP_USER" >/dev/null 2>&1 || die "user $APP_USER does not exist"
APP_GROUP="$(id -gn "$APP_USER")"

as_app() { runuser -u "$APP_USER" -- "$@"; }
chown_root() { [[ "$NONROOT_TEST" == 1 ]] || chown "$@"; }
exists() { if [[ -e "$1" || -L "$1" ]]; then return 0; fi; return 1; }
dropin() { echo "$SYSTEMD_DIR/$1.service.d/$DROPIN_NAME"; }
unit_exists() { systemctl cat "$1.service" >/dev/null 2>&1; }
# Tests only: fail (or get a signal: MIGRATE_TEST_SIGNAL=TERM|HUP|INT) at a named point,
# to exercise the undo.
fail_point() {
  [[ "$NONROOT_TEST" == 1 && "${MIGRATE_TEST_FAIL_AT:-}" == "$1" ]] || return 0
  case "${MIGRATE_TEST_SIGNAL:-0}" in
    1 | TERM) kill -TERM "$$" ;;
    HUP | INT) kill "-$MIGRATE_TEST_SIGNAL" "$$" ;;
  esac
  die "test failure at $1"
}
ver_ge() { if [[ "$1" == "$2" || "$(printf '%s\n%s\n' "$1" "$2" | sort -V | tail -n 1)" == "$1" ]]; then return 0; fi; return 1; }

# KEY=VALUE file parsed (never executed): sets the listed keys. Later lines win.
parse_kv() {
  local file="$1" line key val
  shift
  while IFS= read -r line || [[ -n "$line" ]]; do
    line="${line%$'\r'}"
    [[ "$line" =~ ^[[:space:]]*(export[[:space:]]+)?([A-Za-z_][A-Za-z0-9_]*)=(.*)$ ]] || continue
    key="${BASH_REMATCH[2]}"
    val="${BASH_REMATCH[3]}"
    [[ " $* " == *" $key "* ]] || continue
    if [[ "$val" =~ ^\"(.*)\"[[:space:]]*$ || "$val" =~ ^\'(.*)\'[[:space:]]*$ ]]; then val="${BASH_REMATCH[1]}"; fi
    printf -v "$key" '%s' "$val"
  done <"$file"
}

probe_status=""
probe_version=""
probe_code=""
probe() {
  local f body
  f="$(mktemp)"
  probe_code="$(curl -sS --max-time 10 -o "$f" -w '%{http_code}' "$HEALTH_URL" 2>/dev/null)" || probe_code="000"
  body="$(cat -- "$f")"
  rm -f -- "$f"
  probe_status="$(printf '%s' "$body" | sed -n 's/^[^"]*"status"[[:space:]]*:[[:space:]]*"\([a-z]*\)".*/\1/p' | head -n 1)"
  probe_version="$(printf '%s' "$body" | sed -n 's/.*"version"[[:space:]]*:[[:space:]]*"\([0-9A-Za-z.+-]*\)".*/\1/p' | head -n 1)"
}
healthy() { if [[ "$probe_code" == 200 && "$probe_status" =~ ^(ok|degraded)$ ]]; then return 0; fi; return 1; }
# Called from the EXIT trap (undo): every function on that path returns an explicit 0/1.
# A bare `return` in a trap handler returns the status from before the trap (130 after
# Ctrl-C), not the last test's.
version_ok() { # $1: tag the answer must come from, or empty for "any"
  [[ -z "$1" ]] && return 0
  if [[ -n "$probe_version" ]]; then
    if [[ "$probe_version" == "${1#v}" ]]; then return 0; fi
    return 1
  fi
  if ver_ge "$1" "$FIRST_VERSIONED_TAG"; then return 1; fi
  return 0
}
touch_flags() {
  [[ -f "$MAINTENANCE_FLAG" ]] && touch -- "$MAINTENANCE_FLAG"
  if [[ -n "${SYNC_FLAG:-}" && -f "$SYNC_FLAG" ]]; then touch -- "$SYNC_FLAG"; fi
  return 0
}
# A healthy answer within VERIFY_TIMEOUT, then VERIFY_PROBES in a row. $1: tag or empty.
wait_healthy() {
  local deadline=$((SECONDS + VERIFY_TIMEOUT)) n=1
  while :; do
    touch_flags
    probe
    if healthy; then break; fi
    if ((SECONDS >= deadline)); then
      log "health check failed: HTTP $probe_code, status ${probe_status:-none}${probe_version:+, version $probe_version}"
      return 1
    fi
    sleep 5
  done
  while :; do
    if ! version_ok "$1"; then
      log "health check failed: answered for version '${probe_version:-none}', expected ${1#v}"
      return 1
    fi
    log "health: probe $n/$VERIFY_PROBES: HTTP $probe_code, status $probe_status${probe_version:+, version $probe_version}"
    ((n < VERIFY_PROBES)) || return 0
    sleep "$VERIFY_PROBE_INTERVAL"
    touch_flags
    probe
    n=$((n + 1))
    if ! healthy; then
      log "health check failed: probe $n/$VERIFY_PROBES after a healthy answer: HTTP $probe_code, status ${probe_status:-none}"
      return 1
    fi
  done
}

print_rollback_recipe() {
  local legacy="$1"
  cat <<EOF

To go back to the single checkout later (as root). Data written since the migration
lives in $APP_BASE/shared/data; the old checkout still has the database as it was at
the migration. To keep the newer data, do the commented step before starting the app.

  systemctl disable --now price-checker-auto-update.timer 2>/dev/null || true
  systemctl stop $SERVICE
  systemctl disable $RESUME_UNIT.service 2>/dev/null || true
  rm -f $(dropin "$SERVICE") $(dropin "$BACKUP_UNIT") $(dropin "$HEALTH_UNIT")
  # and $SYSTEMD_DIR/$UPDATE_UNIT.service, $SYSTEMD_DIR/$RESUME_UNIT.service if this script installed them
  systemctl daemon-reload
  mv $APP_BASE $APP_BASE.release-layout-\$(date +%Y%m%d-%H%M%S)
  mv $legacy $APP_BASE
  # optional, keep newer data: move $APP_BASE/data/price-checker.db* aside, then
  #    cp -p <the renamed release-layout dir>/shared/data/price-checker.db* $APP_BASE/data/
  systemctl start $SERVICE
  curl -s $HEALTH_URL
EOF
}

# --- Already converted? ----------------------------------------------------------------
if [[ -L "$APP_BASE/current" && -d "$APP_BASE/releases" && ! -e "$APP_BASE/.git" ]]; then
  log "$APP_BASE already uses the release layout (current -> $(readlink "$APP_BASE/current"))"
  [[ -d "$APP_BASE/current/" ]] || die "$APP_BASE/current is a broken link; fix it by hand"
  [[ -f "$(dropin "$SERVICE")" ]] ||
    [[ "$(systemctl show -p WorkingDirectory --value "$SERVICE" 2>/dev/null)" == "$APP_BASE/current" ]] ||
    die "$SERVICE does not run from $APP_BASE/current (no $(dropin "$SERVICE")); check the unit"
  probe
  if healthy; then log "health: $probe_status; nothing to do"; else log "WARNING: health is ${probe_status:-unreachable} (HTTP $probe_code)"; fi
  exit 0
fi
if [[ ! -e "$APP_BASE" ]]; then
  found="$(find "$(dirname -- "$APP_BASE")" -maxdepth 1 -name "$(basename -- "$APP_BASE").pre-release-*" 2>/dev/null | sort | tail -n 1)"
  die "$APP_BASE does not exist${found:+; an interrupted migration left $found: rename it back to $APP_BASE and start $SERVICE}"
fi

# --- Preflight -------------------------------------------------------------------------
log "checking $APP_BASE"
for tool in git sqlite3 curl flock runuser systemctl du df stat install timeout tar setfacl sysctl find; do
  command -v "$tool" >/dev/null 2>&1 || die "required tool missing: $tool (setfacl: package acl)"
done
[[ "$(sysctl -n fs.protected_hardlinks 2>/dev/null)" == 1 ]] ||
  die "fs.protected_hardlinks is not 1 (set it: sysctl -w fs.protected_hardlinks=1, and in /etc/sysctl.d/)"
NPM_BIN="$(as_app env PATH="$BUILD_PATH" sh -c 'command -v npm')" || die "npm is not on the PATH for $APP_USER"
as_app env PATH="$BUILD_PATH" sh -c 'command -v node && command -v sqlite3' >/dev/null ||
  die "node or sqlite3 is not on the PATH for $APP_USER"
FLOCK_BIN="$(command -v flock)"

[[ -d "$APP_BASE/.git" && -f "$APP_BASE/package.json" ]] || die "$APP_BASE is not a git checkout of the app"
grep -q '"name": *"price-checker"' "$APP_BASE/package.json" || die "$APP_BASE/package.json is not the price-checker app"
for d in releases current shared repo.git bin; do
  exists "$APP_BASE/$d" && die "$APP_BASE/$d already exists: half-converted install? Sort it out by hand"
done
[[ "$(stat -c %U "$APP_BASE")" == "$APP_USER" ]] || die "$APP_BASE is owned by $(stat -c %U "$APP_BASE"), expected $APP_USER"
exists "$LEGACY" && die "$LEGACY already exists"
if exists "$STAGING"; then
  [[ -d "$STAGING" && -f "$STAGING/$STAGING_MARKER" ]] || die "$STAGING exists and was not made by this script"
  log "a previous run left $STAGING; it will be rebuilt"
fi

# The build user: separate from the app user, never in the app's group.
if id "$BUILD_USER" >/dev/null 2>&1; then
  [[ "$(id -u "$BUILD_USER")" != 0 ]] || die "BUILD_USER $BUILD_USER is root (uid 0)"
  if [[ "$NONROOT_TEST" != 1 ]]; then
    [[ "$BUILD_USER" != "$APP_USER" && "$(id -u "$BUILD_USER")" != "$(id -u "$APP_USER")" ]] ||
      die "BUILD_USER must not be the app user"
    id -nG "$BUILD_USER" | tr ' ' '\n' | grep -qxF -- "$APP_GROUP" &&
      die "$BUILD_USER is in group $APP_GROUP; it must not be (it could read shared/)"
  fi
  NEED_BUILD_USER=0
else
  [[ "$NONROOT_TEST" != 1 ]] || die "build user $BUILD_USER does not exist"
  command -v useradd >/dev/null 2>&1 || die "useradd is missing (needed to create $BUILD_USER)"
  NEED_BUILD_USER=1
fi

# Whether cron (or at) would accept jobs from USER: an allow file exists and lists it, or
# there is none and the deny file does not list it (same rule as scripts/auto-update.sh).
sched_permits() { # USER ALLOW DENY
  local f="$3"
  [[ -e "$2" ]] && f="$2"
  if awk -v u="$1" '{gsub(/^[ \t]+|[ \t]+$/, "")} $0 == u {found = 1} END {exit !found}' "$f" 2>/dev/null; then
    [[ "$f" == "$2" ]]
  else
    [[ "$f" != "$2" ]]
  fi
}
# An allow file wins over the deny file the migration writes: one that lists the build
# user would let it schedule jobs that run outside a build.
for pair in "cron:$CRON_ALLOW" "at:$AT_ALLOW"; do
  if [[ -e "${pair#*:}" ]] && sched_permits "$BUILD_USER" "${pair#*:}" /nonexistent; then
    die "${pair#*:} lists the build user $BUILD_USER, so ${pair%%:*} would run its jobs; remove it from that file"
  fi
done

# Repository: only from the root-owned config (or the public default), never from the
# checkout's origin, which the app user controls.
AUTO_UPDATE_REPO_URL="" AUTO_UPDATE_ALLOWED_SIGNERS="" AUTO_UPDATE_VERIFY_SIGNATURES="" AUTO_UPDATE_ALLOW_UNSIGNED=""
if exists "$CONF_FILE"; then
  [[ -f "$CONF_FILE" && ! -L "$CONF_FILE" && "$(stat -c %u -- "$CONF_FILE")" == "$(id -u)" ]] ||
    die "$CONF_FILE must be a regular file owned by root"
  (((8#$(stat -c %a -- "$CONF_FILE") & 8#022) == 0)) || die "$CONF_FILE must not be writable by group or others"
  parse_kv "$CONF_FILE" AUTO_UPDATE_REPO_URL AUTO_UPDATE_ALLOWED_SIGNERS AUTO_UPDATE_VERIFY_SIGNATURES AUTO_UPDATE_ALLOW_UNSIGNED
  NEED_CONF=0
else
  NEED_CONF=1
fi
REPO_URL="${AUTO_UPDATE_REPO_URL:-$DEFAULT_REPO_URL}"
[[ -n "$REPO_URL" && ! "$REPO_URL" =~ [[:space:]] ]] || die "AUTO_UPDATE_REPO_URL in $CONF_FILE is invalid"

unit_exists "$SERVICE" || die "systemd unit $SERVICE.service not found"
for u in "$UPDATE_UNIT" "$RESUME_UNIT" price-checker; do
  [[ -f "$DEPLOY_DIR/$u.service.example" ]] || die "$DEPLOY_DIR/$u.service.example not found: run this script from a checkout of the release that ships it"
done
# The app's start gate (ExecCondition=, continuation lines included) as the example unit
# has it, with this install's paths.
GATE_LINE="$(awk '/^ExecCondition=/ {f = 1} f {print; if ($0 !~ /\\$/) exit}' "$DEPLOY_DIR/price-checker.service.example" |
  sed -e "s|/opt/pricechecker|$APP_BASE|g" -e "s|/run/price-checker/updater-start|$UPDATER_START_FLAG|g")"
[[ "$GATE_LINE" == ExecCondition=+/bin/sh* && "$GATE_LINE" == *"$APP_BASE/shared/state/switch-in-progress"* &&
  "$GATE_LINE" == *"$UPDATER_START_FLAG"* && "$GATE_LINE" == *"$APP_BASE/bin/auto-update.sh"* &&
  "$GATE_LINE" == *HELD_JOURNAL_SHA256* && "$GATE_LINE" == *price-checker-start-gate-v* ]] ||
  die "no usable ExecCondition= in $DEPLOY_DIR/price-checker.service.example"
wd="$(systemctl show -p WorkingDirectory --value "$SERVICE")"
[[ "$wd" == "$APP_BASE" ]] || die "$SERVICE runs in '$wd', expected $APP_BASE"
for u in "$SERVICE" "$BACKUP_UNIT" "$HEALTH_UNIT"; do
  [[ -e "$(dropin "$u")" ]] && die "$(dropin "$u") already exists"
done
if unit_exists "$BACKUP_UNIT" && systemctl is-active --quiet "$BACKUP_UNIT"; then
  die "a backup ($BACKUP_UNIT) is running right now; try again when it has finished"
fi
EXTRA_UNITS=()
for u in "$BACKUP_UNIT" "$HEALTH_UNIT"; do
  if unit_exists "$u"; then
    if systemctl cat "$u.service" | grep -q "^ExecStart=.*$APP_BASE/scripts/"; then
      EXTRA_UNITS+=("$u")
    else
      log "WARNING: $u.service does not run a script from $APP_BASE/scripts/; leaving it alone"
    fi
  fi
done

TAG="$(as_app git -C "$APP_BASE" describe --tags --exact-match HEAD 2>/dev/null)" ||
  die "the checkout is not on a release tag (git describe --tags --exact-match HEAD)"
[[ "$TAG" =~ $TAG_RE ]] || die "the checkout is on tag '$TAG', expected vX.Y.Z"
HEAD_COMMIT="$(as_app git -C "$APP_BASE" rev-parse HEAD)"
dirty="$(as_app git -C "$APP_BASE" status --porcelain --untracked-files=no)"
[[ -z "$dirty" ]] || die "the checkout has local changes to tracked files; they would not be in the new release:
$dirty"
remote_refs="$(timeout 300 git ls-remote "$REPO_URL" "refs/tags/$TAG" "refs/tags/$TAG^{}" 2>/dev/null)" ||
  die "cannot read $REPO_URL as root; set AUTO_UPDATE_REPO_URL in $CONF_FILE to a URL root can fetch (https)"
printf '%s\n' "$remote_refs" | awk '{print $1}' | grep -qx "$HEAD_COMMIT" ||
  die "$TAG on $REPO_URL is not the commit the checkout runs ($HEAD_COMMIT)"

ENV_SRC="$APP_BASE/.env"
[[ -f "$ENV_SRC" ]] || die "$ENV_SRC not found"
if grep -Eq '^[[:space:]]*(export[[:space:]]+)?(SQLITE_PATH|KIOSK_LOGO_PATH)=' "$ENV_SRC"; then
  die "$ENV_SRC sets SQLITE_PATH or KIOSK_LOGO_PATH; the new layout sets both in the unit. Remove those lines (the database must be at $APP_BASE/data/price-checker.db) and run again"
fi
# Automatic updates deploy what a tag points at, as root: AUTO_UPDATE=on needs tag
# signature checks (same rule as scripts/auto-update.sh, which refuses and alerts).
AUTO_UPDATE_EFF="${AUTO_UPDATE:-}"
if [[ -z "$AUTO_UPDATE_EFF" ]]; then
  AUTO_UPDATE=""
  parse_kv "$ENV_SRC" AUTO_UPDATE
  AUTO_UPDATE_EFF="$AUTO_UPDATE"
fi
if [[ "$AUTO_UPDATE_EFF" == on && "$AUTO_UPDATE_ALLOW_UNSIGNED" != 1 ]] &&
  [[ -z "$AUTO_UPDATE_ALLOWED_SIGNERS" || "$AUTO_UPDATE_VERIFY_SIGNATURES" == 0 ]]; then
  die "AUTO_UPDATE=on but $CONF_FILE does not check tag signatures (AUTO_UPDATE_ALLOWED_SIGNERS); the updater would refuse to run. Set up tag signatures (docs: Tag signatures), set AUTO_UPDATE_ALLOW_UNSIGNED=1 there, or set AUTO_UPDATE=off in $ENV_SRC for now"
fi
DB_SRC="$APP_BASE/data/price-checker.db"
[[ -f "$DB_SRC" ]] || die "database not found at $DB_SRC"
LOGO_SRC="$APP_BASE/public/kiosk-screensaver.png"

# Backups must keep going to a directory outside the app directory: the backup unit's
# default ($APP_DIR/backups) would move into the root-owned layout (or stay in the old
# checkout) without anyone noticing.
if [[ " ${EXTRA_UNITS[*]-} " == *" $BACKUP_UNIT "* ]]; then
  BACKUP_DIR_EFF=""
  for kv in $(systemctl show -p Environment --value "$BACKUP_UNIT" 2>/dev/null); do
    [[ "$kv" == BACKUP_DIR=* ]] && BACKUP_DIR_EFF="${kv#BACKUP_DIR=}"
  done
  BACKUP_DIR=""
  parse_kv "$ENV_SRC" BACKUP_DIR # EnvironmentFile= wins over Environment=
  [[ -n "$BACKUP_DIR" ]] && BACKUP_DIR_EFF="$BACKUP_DIR"
  [[ -n "$BACKUP_DIR_EFF" ]] ||
    die "$BACKUP_UNIT has no BACKUP_DIR (it would default to $APP_BASE/backups); set Environment=BACKUP_DIR=/var/lib/price-checker-backups in the unit (see deploy/price-checker-backup.service.example) and run again"
  [[ "$BACKUP_DIR_EFF" == /* ]] || BACKUP_DIR_EFF="$APP_BASE/$BACKUP_DIR_EFF"
  bd="$(realpath -m -- "$BACKUP_DIR_EFF")"
  if [[ "$bd" == "$APP_BASE" || "$bd" == "$APP_BASE"/* || "$bd" == "$APP_BASE".* ]]; then
    die "BACKUP_DIR ($BACKUP_DIR_EFF) is inside $APP_BASE; move it out (e.g. /var/lib/price-checker-backups, and move the existing backups there) and run again"
  fi
fi

db_kb="$(du -skL -- "$DB_SRC" | awk '{print $1}')"
app_kb="$(du -sk --exclude=./data --exclude=./backups -- "$APP_BASE" | awk '{print $1}')"
need_kb=$(((app_kb + db_kb) * 12 / 10 + 262144))
avail_kb="$(df -Pk -- "$(dirname -- "$APP_BASE")" | awk 'NR == 2 {print $4}')"
((avail_kb >= need_kb)) || die "not enough disk space: $((avail_kb / 1024)) MiB free next to $APP_BASE, need about $((need_kb / 1024)) MiB"

probe
healthy || die "the app is not healthy now (HTTP $probe_code, status ${probe_status:-none}); fix that first"

TIMERS=()
for u in "$BACKUP_UNIT" "$HEALTH_UNIT"; do
  if systemctl is-active --quiet "$u.timer" 2>/dev/null; then TIMERS+=("$u.timer"); fi
done

log "ok: $APP_BASE is on $TAG ($HEAD_COMMIT), health $probe_status, ${avail_kb} KiB free (need ~${need_kb})"
log "plan:"
((NEED_BUILD_USER)) && log "  create the build user $BUILD_USER (system user, no login, no home)"
log "  list $BUILD_USER in $CRON_DENY and $AT_DENY (created if missing, contents kept)"
((NEED_CONF)) && log "  write $CONF_FILE (AUTO_UPDATE_REPO_URL=$REPO_URL)"
log "  build $STAGING/releases/$TAG from $REPO_URL as $BUILD_USER (app keeps running)"
log "  pause ${TIMERS[*]:-no timers} and syncs; stop $SERVICE; copy data/price-checker.db*, .env$([[ -f "$LOGO_SRC" ]] && echo ' and public/kiosk-screensaver.png') into shared/"
log "  rename $APP_BASE -> $LEGACY (kept), $STAGING -> $APP_BASE"
log "  add drop-ins for: $SERVICE ${EXTRA_UNITS[*]-}; install $UPDATE_UNIT.service and $RESUME_UNIT.service (enabled) unless present"
log "  start $SERVICE and check health (undo automatically if anything fails)"
if [[ "$DRY_RUN" == 1 ]]; then
  log "DRY RUN: nothing changed"
  exit 0
fi

# --- Undo (one path for every failure once the timers are paused) -------------------------
# PHASE: none -> quiesced -> stopped -> moved-old -> moved-new -> dropins -> started -> done
# The undo decides from what is on disk, not from PHASE: a signal can land between a
# rename and the PHASE update.
PHASE=none
COMMITTED=0
LEGACY_MODE="$(stat -c %a -- "$APP_BASE")"
SYNC_FLAG=""
BUILD_WORK=""
BUILD_OUT=""
UNIT_MARK="Written by scripts/migrate-to-release-layout.sh on $STAMP"
restart_timers() {
  local t
  for t in ${TIMERS[@]+"${TIMERS[@]}"}; do systemctl start "$t" || log "WARNING: could not restart $t"; done
}
# shellcheck disable=SC2317 # called from the EXIT trap
our_unit_files() { # drop-ins and units this run wrote (they carry its stamp)
  local f
  for f in "$(dropin "$SERVICE")" "$(dropin "$BACKUP_UNIT")" "$(dropin "$HEALTH_UNIT")" \
    "$SYSTEMD_DIR/$UPDATE_UNIT.service" "$SYSTEMD_DIR/$RESUME_UNIT.service"; do
    if [[ -f "$f" ]] && grep -qF -- "$UNIT_MARK" "$f"; then printf '%s\n' "$f"; fi
  done
}
# shellcheck disable=SC2317 # called from the EXIT trap
undo() {
  set +e
  log "ERROR: undoing the migration (failed in phase $PHASE)"
  local -a ours=()
  local f ok=1
  mapfile -t ours < <(our_unit_files)
  if ((${#ours[@]})) || exists "$LEGACY"; then systemctl stop "$SERVICE"; fi
  if ((${#ours[@]})); then
    for f in "${ours[@]}"; do [[ "$f" == "$SYSTEMD_DIR/$RESUME_UNIT.service" ]] && systemctl disable "$RESUME_UNIT.service"; done
    rm -f -- "${ours[@]}"
    systemctl daemon-reload
    log "removed ${ours[*]}"
  fi
  if ((${ENABLED_RESUME:-0})) && [[ " ${ours[*]-} " != *" $SYSTEMD_DIR/$RESUME_UNIT.service "* ]]; then
    systemctl disable "$RESUME_UNIT.service" # it was there, not enabled, before this run
  fi
  if exists "$LEGACY"; then
    # Renamed aside: whatever is at APP_BASE now is the new layout.
    if exists "$APP_BASE"; then
      mv -T -- "$APP_BASE" "$FAILED" && log "the new layout is kept in $FAILED"
    fi
    mv -T -- "$LEGACY" "$APP_BASE" || log "URGENT: could not rename $LEGACY back to $APP_BASE; do it by hand"
  fi
  chmod "$LEGACY_MODE" -- "$APP_BASE"
  rm -f -- "$STAGING/shared/state/sync-paused" "$FAILED/shared/state/sync-paused"
  systemctl is-active --quiet "$SERVICE" || systemctl start "$SERVICE"
  # Done only when the old checkout is back where it was, the unit runs it, and it is healthy.
  if [[ ! -d "$APP_BASE/.git" || -e "$APP_BASE/current" || -e "$APP_BASE/releases" ]]; then
    log "URGENT: $APP_BASE is not the old checkout"
    ok=0
  elif [[ "$(systemctl show -p WorkingDirectory --value "$SERVICE")" != "$APP_BASE" ]]; then
    log "URGENT: $SERVICE does not run from $APP_BASE"
    ok=0
  elif ! wait_healthy "$TAG"; then
    ok=0
  fi
  restart_timers
  rm -f -- "$MAINTENANCE_FLAG"
  if ((ok)); then
    log "undone: the old checkout runs again from $APP_BASE (failed phase: $PHASE); check: journalctl -u $SERVICE"
  else
    log "URGENT: undo finished, but the old app is not back and healthy; check: systemctl status $SERVICE; journalctl -u $SERVICE"
  fi
  UNDO_OK=$ok
}
# shellcheck disable=SC2317 # called from the EXIT trap
on_exit() {
  local rc=$?
  trap '' INT TERM HUP # one undo, not interrupted by a second Ctrl-C (set first)
  if [[ -n "$BUILD_WORK" ]]; then rm -rf -- "$BUILD_WORK"; fi
  if [[ -n "$BUILD_OUT" ]]; then rm -f -- "$BUILD_OUT"; fi
  if ((COMMITTED)); then return 0; fi
  if [[ "$PHASE" == none ]]; then
    # Nothing stopped yet; only the checkout's permissions may have been narrowed.
    chmod "$LEGACY_MODE" -- "$APP_BASE" 2>/dev/null || true
    return 0
  fi
  UNDO_OK=0
  undo
  ((rc != 0)) || rc=1
  ((UNDO_OK)) || rc=2
  exit "$rc"
}
trap on_exit EXIT
trap 'exit 130' INT TERM HUP

# --- Build user and root config ----------------------------------------------------------
if ((NEED_BUILD_USER)); then
  nologin="$(command -v nologin || echo /usr/sbin/nologin)"
  useradd --system --user-group --no-create-home --home-dir /nonexistent --shell "$nologin" \
    --comment "price-checker release builds" "$BUILD_USER"
  log "created build user $BUILD_USER"
fi
BUILD_GROUP="$(id -gn "$BUILD_USER")"
# No cron or at jobs for the build user: nothing of its may run outside a build.
deny_build_user() { # FILE: add BUILD_USER to a cron/at deny list, keeping what is there
  local f="$1"
  if exists "$f" && { [[ -L "$f" ]] || [[ ! -f "$f" ]]; }; then die "$f is not a regular file"; fi
  if [[ -f "$f" ]] && grep -qxF -- "$BUILD_USER" "$f"; then return 0; fi
  if [[ ! -e "$f" ]]; then
    install -m 644 /dev/null "$f" || die "could not create $f"
  elif [[ -s "$f" && -n "$(tail -c 1 -- "$f")" ]]; then
    echo >>"$f" || die "could not write $f"
  fi
  printf '%s\n' "$BUILD_USER" >>"$f" || die "could not write $f"
  log "listed $BUILD_USER in $f"
  return 0
}
deny_build_user "$CRON_DENY"
deny_build_user "$AT_DENY"
sched_permits "$BUILD_USER" "$CRON_ALLOW" "$CRON_DENY" && die "cron would still accept jobs from $BUILD_USER ($CRON_ALLOW, $CRON_DENY)"
sched_permits "$BUILD_USER" "$AT_ALLOW" "$AT_DENY" && die "at would still accept jobs from $BUILD_USER ($AT_ALLOW, $AT_DENY)"
if ((NEED_CONF)); then
  install -d -m 755 -- "$(dirname -- "$CONF_FILE")"
  printf '%s\n' "# scripts/auto-update.sh settings only root may change. Parsed, never executed." \
    "AUTO_UPDATE_REPO_URL=$REPO_URL" \
    "# Deploy only tags signed with a key in this allowed-signers file (see docs/on-prem-deployment.md," \
    "# Tag signatures). Required for AUTO_UPDATE=on unless AUTO_UPDATE_ALLOW_UNSIGNED=1 below." \
    "# AUTO_UPDATE_ALLOWED_SIGNERS=/etc/price-checker/allowed_signers" \
    "# AUTO_UPDATE_ALLOW_UNSIGNED=1" >"$CONF_FILE.tmp"
  chmod 600 -- "$CONF_FILE.tmp"
  mv -f -- "$CONF_FILE.tmp" "$CONF_FILE"
  log "wrote $CONF_FILE"
fi

# --- Build the first release in a staging directory --------------------------------------
if exists "$STAGING"; then rm -rf -- "$STAGING"; fi
install -d -m 755 -- "$STAGING"
touch -- "$STAGING/$STAGING_MARKER"
install -d -m 755 -- "$STAGING/releases" "$STAGING/bin" "$STAGING/bin/lib"
install -d -m 750 -- "$STAGING/shared" "$STAGING/shared/state"
chown_root "root:$APP_GROUP" "$STAGING/shared" "$STAGING/shared/state"
install -d -o "$APP_USER" -g "$APP_GROUP" -m 700 -- "$STAGING/shared/data" "$STAGING/shared/pre-update"
install -d -o "$APP_USER" -g "$APP_GROUP" -m 755 -- "$STAGING/shared/public"
: >"$STAGING/shared/deploy.lock"
chmod 644 -- "$STAGING/shared/deploy.lock"
# The build user must not read the live checkout (.env, database) during the build.
chmod o-rwx -- "$APP_BASE"

log "creating the repository mirror from $REPO_URL"
git init -q --bare "$STAGING/repo.git"
chmod 700 -- "$STAGING/repo.git" # root's alone; the build gets the tree through git archive
timeout 300 git --git-dir="$STAGING/repo.git" fetch -q --prune --no-tags "$REPO_URL" \
  '+refs/heads/main:refs/heads/main' '+refs/tags/*:refs/tags/*' || die "git fetch from $REPO_URL failed"
[[ "$(git --git-dir="$STAGING/repo.git" rev-parse "refs/tags/$TAG^{commit}")" == "$HEAD_COMMIT" ]] ||
  die "$TAG in the mirror is not $HEAD_COMMIT"
git --git-dir="$STAGING/repo.git" merge-base --is-ancestor "$HEAD_COMMIT" refs/heads/main ||
  die "$TAG is not on main"

REL_TMP="$STAGING/releases/$TAG.tmp"
BUILD_WORK="$STAGING/releases/.build-$TAG"
# Processes of the build user: none may outlive the build, since root works on what it
# left (the non-root test mode builds as the invoking user and skips this).
build_user_procs() { [[ "$NONROOT_TEST" != 1 ]] && pgrep -u "$BUILD_USER" >/dev/null 2>&1; }
# Remove the build user's crontab and at jobs, then confirm none is left (no spool file, crontab -l shows
# nothing, atq lists none of its jobs); 1 and JOBS_LEFT when one is.
clear_build_user_jobs() {
  local j
  JOBS_LEFT=""
  [[ "$NONROOT_TEST" != 1 ]] || return 0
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
stop_build_user() { # SIGKILL every process of the build user; 1 when one survives
  for _ in $(seq 1 50); do
    build_user_procs || return 0
    pkill -KILL -u "$BUILD_USER" 2>/dev/null || true
    sleep 0.2
  done
  ! build_user_procs
}
stop_build_user || die "processes of $BUILD_USER survive SIGKILL"
clear_build_user_jobs || die "could not remove $JOBS_LEFT of $BUILD_USER"
log "building $TAG ($HEAD_COMMIT) as $BUILD_USER while the app keeps running"
install -d -o "$BUILD_USER" -g "$BUILD_GROUP" -m 700 -- "$REL_TMP" "$BUILD_WORK" "$BUILD_WORK/home" "$BUILD_WORK/db"
git --git-dir="$STAGING/repo.git" archive --format=tar "$HEAD_COMMIT" | runuser -u "$BUILD_USER" -- tar -x -C "$REL_TMP" -f - ||
  die "could not unpack $TAG"
BUILD_OUT="$(mktemp)"
set +e
# shellcheck disable=SC2016 # $1 is expanded by the inner sh
timeout --kill-after=60 "$BUILD_TIMEOUT" \
  runuser -u "$BUILD_USER" -- env -i HOME="$BUILD_WORK/home" PATH="$BUILD_PATH" LANG=C.UTF-8 \
  NEXT_TELEMETRY_DISABLED=1 npm_config_cache="$BUILD_WORK/home/.npm" npm_config_update_notifier=false \
  SQLITE_PATH="$BUILD_WORK/db/build.db" \
  sh -c 'cd "$1" && npm ci --no-audit --no-fund && npm run build' build "$REL_TMP" >"$BUILD_OUT" 2>&1 </dev/null
build_rc=$?
set -e
# A file, not a pipe: a process left behind holding the pipe would keep this run waiting.
head -c 1048576 -- "$BUILD_OUT" | sed 's/^/migrate: build: /'
rm -f -- "$BUILD_OUT"
BUILD_OUT=""
# Before root touches anything the build user made (as in scripts/auto-update.sh): no
# build-user process left (one still running 5 s after the build is refused), the tree
# closed and root-owned without following links, no symlink where root writes.
for _ in $(seq 1 25); do
  build_user_procs || break
  sleep 0.2
done
if build_user_procs; then
  stop_build_user || true
  clear_build_user_jobs || true
  die "processes of $BUILD_USER were still running after the build (killed); the build is not used and the live app was not touched"
fi
chown_root -h root:root "$REL_TMP" "$BUILD_WORK"
chmod 700 -- "$REL_TMP" "$BUILD_WORK"
stop_build_user || die "processes of $BUILD_USER survive SIGKILL"
clear_build_user_jobs || die "could not remove $JOBS_LEFT of $BUILD_USER (cron/at jobs the build left); the live app was not touched"
rm -rf -- "$BUILD_WORK"
BUILD_WORK=""
((build_rc == 0)) || die "the build failed (exit $build_rc); the live app was not touched ($STAGING is left for inspection)"
# As in scripts/auto-update.sh: the build user's ACLs removed (without following links)
# and no file with a hard link outside the tree (links inside it, which npm ci makes for
# package binaries, are fine), before the recursive chown.
setfacl -R -P -b -k -- "$REL_TMP" || die "could not remove ACLs from $REL_TMP"
# Inode and link count only (names, newlines included, never reach the counting).
hl_scan="$(find "$REL_TMP" -xdev ! -type d -links +1 -printf '%i %n\n' 2>/dev/null)" || die "could not scan $REL_TMP for hard links"
hl_bad="$(printf '%s\n' "$hl_scan" | awk 'NF == 2 {n[$1]++; links[$1] = $2} END {for (i in n) if (n[i] != links[i]) {print i; exit}}')"
[[ -z "$hl_bad" ]] || die "the build left a file with a hard link outside the release ($(find "$REL_TMP" -xdev -inum "$hl_bad" -printf '%P' -quit 2>/dev/null | tr -c '[:print:]' '?')); the live app was not touched"
chown_root -hR "root:$APP_GROUP" "$REL_TMP"
chmod -R u+rwX,g+rX,g-w,o-rwx -- "$REL_TMP"
real_or_absent() { # PATH d|f: not a symlink; absent, or a directory (d) / regular file (f)
  [[ ! -L "$1" ]] || return 1
  [[ ! -e "$1" ]] || [[ "$2" == d && -d "$1" ]] || [[ "$2" == f && -f "$1" ]]
}
planted=()
for p in .next:d .next/cache:d .next/BUILD_ID:f public:d public/kiosk-screensaver.png:f .release-commit:f package.json:f; do
  real_or_absent "$REL_TMP/${p%:*}" "${p##*:}" || planted+=("${p%:*}")
done
((${#planted[@]} == 0)) || die "the build left a symlink or the wrong kind of file at ${planted[*]} (paths root writes to); the live app was not touched"
[[ -f "$REL_TMP/.next/BUILD_ID" ]] || die "the build produced no .next/BUILD_ID"
# Read-only for the app except .next/cache (next start's image cache).
rm -rf -- "$REL_TMP/.next/cache"
install -d -m 750 -- "$REL_TMP/.next/cache" "$REL_TMP/public"
# Releases before 1.3.0 write the logo into public/: link that to shared/ (final path).
rm -f -- "$REL_TMP/public/kiosk-screensaver.png" "$REL_TMP/.release-commit"
ln -s -- "$APP_BASE/shared/public/kiosk-screensaver.png" "$REL_TMP/public/kiosk-screensaver.png"
printf '%s\n' "$HEAD_COMMIT" >"$REL_TMP/.release-commit"
chmod 640 -- "$REL_TMP/.release-commit"
chown_root -h "root:$APP_GROUP" "$REL_TMP/public" "$REL_TMP/public/kiosk-screensaver.png" "$REL_TMP/.release-commit"
chown_root "$APP_USER:$APP_GROUP" "$REL_TMP/.next/cache"
# On disk before the switch (unflushed after a power cut, its files come back empty).
sync -f -- "$REL_TMP" || die "could not flush $REL_TMP to disk (syncfs)"
mv -T -- "$REL_TMP" "$STAGING/releases/$TAG"
ln -s -- "releases/$TAG" "$STAGING/current"

log "installing ops scripts into bin/ (root-owned) from $SCRIPT_DIR"
for f in auto-update.sh health-alert.sh backup-db.sh lib/notify.sh; do
  [[ -f "$SCRIPT_DIR/$f" ]] || die "$SCRIPT_DIR/$f not found: run this script from a checkout of the release that ships it"
  install -m 755 -- "$SCRIPT_DIR/$f" "$STAGING/bin/$f"
done
if [[ -d "$APP_BASE/.ssh" ]]; then
  cp -a -- "$APP_BASE/.ssh" "$STAGING/.ssh" # keys for BACKUP_REMOTE; $APP_USER's home stays $APP_BASE
fi
# Root's from the top; -h: `current` is a link, and a chown through it would make the
# release root:root and unreadable for the app.
chown_root -R root:root "$STAGING/bin" "$STAGING/repo.git"
chown_root -h root:root "$STAGING" "$STAGING/releases" "$STAGING/shared/deploy.lock" "$STAGING/current"
{ as_app test -r "$STAGING/current/package.json" && as_app test -r "$STAGING/current/.next/BUILD_ID"; } ||
  die "$APP_USER cannot read the release through $STAGING/current; check the ownership of $STAGING/releases/$TAG (the live app was not touched)"

# --- Switch -----------------------------------------------------------------------------
PHASE=quiesced
for t in ${TIMERS[@]+"${TIMERS[@]}"}; do
  log "pausing $t"
  systemctl stop "$t"
done
# A health check already running finishes first (the v1.2 script ignores the flag).
for _ in $(seq 1 60); do
  systemctl is-active --quiet "$HEALTH_UNIT.service" 2>/dev/null || break
  sleep 1
done
mkdir -p -- "$(dirname -- "$MAINTENANCE_FLAG")"
echo "migrate-to-release-layout (pid $$)" >"$MAINTENANCE_FLAG"
SYNC_FLAG="$STAGING/shared/state/sync-paused"
echo "migrate-to-release-layout (pid $$)" >"$SYNC_FLAG"
chmod 644 -- "$SYNC_FLAG"
fail_point quiesced

log "stopping $SERVICE"
PHASE=stopped
systemctl stop "$SERVICE"
if systemctl is-active --quiet "$SERVICE"; then die "$SERVICE did not stop"; fi
fail_point stopped

log "copying the database, .env and logo into shared/"
for f in price-checker.db price-checker.db-wal price-checker.db-shm; do
  if exists "$APP_BASE/data/$f"; then as_app cp -p -- "$APP_BASE/data/$f" "$STAGING/shared/data/$f" || die "copying data/$f failed"; fi
done
check="$(as_app sqlite3 "$STAGING/shared/data/price-checker.db" "PRAGMA quick_check;" 2>&1 || true)"
[[ "$check" == "ok" ]] || die "the copied database fails quick_check: $(printf '%s' "$check" | head -n 2)"
install -m 640 -- "$ENV_SRC" "$STAGING/shared/.env" || die "copying .env failed"
chown_root "root:$APP_GROUP" "$STAGING/shared/.env" || die "chown of shared/.env failed"
if [[ -f "$LOGO_SRC" ]]; then
  install -o "$APP_USER" -g "$APP_GROUP" -m 644 -- "$LOGO_SRC" "$STAGING/shared/public/kiosk-screensaver.png" || die "copying the logo failed"
fi

# The copied database is on disk before the app opens it (and writes on top of it).
sync -f -- "$STAGING/shared/data" || die "could not flush the copied database to disk (syncfs)"
fail_point copied
rm -f -- "$STAGING/$STAGING_MARKER"
log "renaming $APP_BASE -> $LEGACY and $STAGING -> $APP_BASE"
mv -T -- "$APP_BASE" "$LEGACY" || die "could not rename $APP_BASE"
fail_point renamed-old
PHASE=moved-old
fail_point moved-old
mv -T -- "$STAGING" "$APP_BASE" || die "could not move $STAGING into place"
sync -- "$(dirname -- "$APP_BASE")" || log "WARNING: could not flush $(dirname -- "$APP_BASE") to disk"
fail_point renamed-new
PHASE=moved-new
SYNC_FLAG="$APP_BASE/shared/state/sync-paused"
fail_point moved-new

write_dropin() { # unit, content
  install -d -m 755 -- "$SYSTEMD_DIR/$1.service.d"
  printf '%s\n' "# Written by scripts/migrate-to-release-layout.sh on $STAMP: run from the release" \
    "# layout. Delete this file and run 'systemctl daemon-reload' to undo." "$2" >"$(dropin "$1")"
  chmod 644 -- "$(dropin "$1")"
}
PHASE=dropins
write_dropin "$SERVICE" "[Service]
WorkingDirectory=$APP_BASE/current
EnvironmentFile=
EnvironmentFile=-$APP_BASE/shared/.env
Environment=SQLITE_PATH=$APP_BASE/shared/data/price-checker.db
Environment=KIOSK_LOGO_PATH=$APP_BASE/shared/public/kiosk-screensaver.png
Environment=SYNC_PAUSE_FILE=$APP_BASE/shared/state/sync-paused
Environment=SYNC_PAUSE_JOURNAL=$APP_BASE/shared/state/switch-in-progress
# Start gate (see deploy/price-checker.service.example): while a release switch journal
# exists, only the updater's start permit ($UPDATER_START_FLAG) lets a start through, so
# no boot or manual start runs a release, possibly the old one, mid-switch.
$GATE_LINE
ExecStart=
ExecStart=$NPM_BIN run start --prefix $APP_BASE/current"
for u in ${EXTRA_UNITS[@]+"${EXTRA_UNITS[@]}"}; do
  if [[ "$u" == "$BACKUP_UNIT" ]]; then
    write_dropin "$u" "[Service]
WorkingDirectory=$APP_BASE
EnvironmentFile=
EnvironmentFile=-$APP_BASE/shared/.env
Environment=SQLITE_PATH=$APP_BASE/shared/data/price-checker.db
Environment=KIOSK_LOGO_PATH=$APP_BASE/shared/public/kiosk-screensaver.png
# Wait for a running update (scripts/auto-update.sh holds this lock) instead of overlapping.
ExecStart=
ExecStart=$FLOCK_BIN -w 2700 $APP_BASE/shared/deploy.lock $APP_BASE/bin/backup-db.sh
TimeoutStartSec=75min"
  else
    write_dropin "$u" "[Service]
WorkingDirectory=$APP_BASE
EnvironmentFile=
EnvironmentFile=-$APP_BASE/shared/.env
ExecStart=
ExecStart=$APP_BASE/bin/health-alert.sh"
  fi
done
# The updater's unit and the boot-time resume unit, unless the admin has their own.
RESUME_WAS_ENABLED=0
if systemctl is-enabled --quiet "$RESUME_UNIT.service" 2>/dev/null; then RESUME_WAS_ENABLED=1; fi
install_unit() { # NAME (without .service)
  local dest="$SYSTEMD_DIR/$1.service"
  if exists "$dest"; then
    log "$dest exists; left as it is"
    return 0
  fi
  if ! {
    echo "# $UNIT_MARK from deploy/$1.service.example."
    sed -e "s|/opt/pricechecker|$APP_BASE|g" -e "s|price-checker\.service|$SERVICE.service|g" "$DEPLOY_DIR/$1.service.example"
  } >"$dest.tmp-$$" || ! chmod 644 -- "$dest.tmp-$$" || ! mv -f -- "$dest.tmp-$$" "$dest"; then
    die "could not write $dest"
  fi
  log "installed $dest"
}
install_unit "$UPDATE_UNIT"
install_unit "$RESUME_UNIT"
systemctl daemon-reload
# Enabled whether this run installed it or it was there: the updater refuses to run
# without it (it pairs with the app's start gate).
ENABLED_RESUME=0
if ((!RESUME_WAS_ENABLED)); then ENABLED_RESUME=1; fi
systemctl enable "$RESUME_UNIT.service" || die "systemctl enable $RESUME_UNIT failed"
fail_point dropins

log "starting $SERVICE on $TAG"
PHASE=started
systemctl start "$SERVICE" || die "systemctl start $SERVICE failed"
wait_healthy "$TAG" || die "the app is not healthy on the new layout"

# --- Commit -----------------------------------------------------------------------------
COMMITTED=1
PHASE=committed
rm -f -- "$SYNC_FLAG"
restart_timers
rm -f -- "$MAINTENANCE_FLAG"
log "done: $SERVICE runs $APP_BASE/current -> releases/$TAG; the old checkout is $LEGACY"
print_rollback_recipe "$LEGACY"
cat <<EOF

Next (see "Automatic updates and release layout" in docs/on-prem-deployment.md): set up
tag signatures in $CONF_FILE (AUTO_UPDATE_ALLOWED_SIGNERS; required for AUTO_UPDATE=on),
run the first update attended (sudo AUTO_UPDATE=on $APP_BASE/bin/auto-update.sh), then set
AUTO_UPDATE=on in $APP_BASE/shared/.env and enable the timer. $RESUME_UNIT.service is
enabled: it finishes an interrupted release switch at boot. Remove $LEGACY once you are happy.
EOF
exit 0
