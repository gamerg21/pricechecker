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
#      group) and /etc/price-checker/auto-update.conf (repository URL) when missing
#   3. builds the first release from the commit the checkout is on, as the build user,
#      in a staging directory next to it, while the app keeps running (throwaway
#      SQLITE_PATH, per-build npm cache, timeout). The build user cannot read the live
#      checkout (its "other" permissions are removed) or the new shared/.
#   4. pauses the backup and health-alert timers and syncs (shared/state/sync-paused),
#      stops the app, copies the database (with -wal/-shm), .env and the kiosk logo into
#      shared/, renames the old checkout to /opt/pricechecker.pre-release-<stamp> and the
#      staging directory to /opt/pricechecker
#   5. adds systemd drop-ins (…service.d/10-release-layout.conf) that point the app, backup
#      and health-alert units at the new paths, and starts the app
#   6. checks /api/health (a healthy answer, then VERIFY_PROBES in a row). Any failure from
#      step 4 on (an error, a failed check, Ctrl-C) runs one undo: drop-ins removed,
#      daemon-reload, paths renamed back, the old app restarted, timers restored.
#   7. restores the timers, un-pauses syncs and prints how to roll back by hand later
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
# [/run/price-checker/maintenance], BUILD_PATH [system PATH].
set -euo pipefail
umask 022

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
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
BUILD_PATH="${BUILD_PATH:-/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin}"
DEFAULT_REPO_URL="https://github.com/gamerg21/pricechecker.git"
FIRST_VERSIONED_TAG="v1.3.0"
DROPIN_NAME="10-release-layout.conf"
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
exists() { [[ -e "$1" || -L "$1" ]]; }
dropin() { echo "$SYSTEMD_DIR/$1.service.d/$DROPIN_NAME"; }
unit_exists() { systemctl cat "$1.service" >/dev/null 2>&1; }
# Tests only: fail (or get SIGTERM) at a named point, to exercise the undo.
fail_point() {
  [[ "$NONROOT_TEST" == 1 && "${MIGRATE_TEST_FAIL_AT:-}" == "$1" ]] || return 0
  if [[ "${MIGRATE_TEST_SIGNAL:-0}" == 1 ]]; then kill -TERM "$$"; fi
  die "test failure at $1"
}
ver_ge() { [[ "$1" == "$2" || "$(printf '%s\n%s\n' "$1" "$2" | sort -V | tail -n 1)" == "$1" ]]; }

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
healthy() { [[ "$probe_code" == 200 && "$probe_status" =~ ^(ok|degraded)$ ]]; }
version_ok() { # $1: tag the answer must come from, or empty for "any"
  [[ -z "$1" ]] && return 0
  if [[ -n "$probe_version" ]]; then [[ "$probe_version" == "${1#v}" ]]; return; fi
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
  rm -f $(dropin "$SERVICE") $(dropin "$BACKUP_UNIT") $(dropin "$HEALTH_UNIT")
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
for tool in git sqlite3 curl flock runuser systemctl du df stat install timeout tar; do
  command -v "$tool" >/dev/null 2>&1 || die "required tool missing: $tool"
done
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
  if [[ "$NONROOT_TEST" != 1 ]]; then
    [[ "$BUILD_USER" != "$APP_USER" ]] || die "BUILD_USER must not be the app user"
    id -nG "$BUILD_USER" | tr ' ' '\n' | grep -qxF -- "$APP_GROUP" &&
      die "$BUILD_USER is in group $APP_GROUP; it must not be (it could read shared/)"
  fi
  NEED_BUILD_USER=0
else
  [[ "$NONROOT_TEST" != 1 ]] || die "build user $BUILD_USER does not exist"
  command -v useradd >/dev/null 2>&1 || die "useradd is missing (needed to create $BUILD_USER)"
  NEED_BUILD_USER=1
fi

# Repository: only from the root-owned config (or the public default), never from the
# checkout's origin, which the app user controls.
AUTO_UPDATE_REPO_URL=""
if exists "$CONF_FILE"; then
  [[ -f "$CONF_FILE" && ! -L "$CONF_FILE" && "$(stat -c %u -- "$CONF_FILE")" == "$(id -u)" ]] ||
    die "$CONF_FILE must be a regular file owned by root"
  (((8#$(stat -c %a -- "$CONF_FILE") & 8#022) == 0)) || die "$CONF_FILE must not be writable by group or others"
  parse_kv "$CONF_FILE" AUTO_UPDATE_REPO_URL
  NEED_CONF=0
else
  NEED_CONF=1
fi
REPO_URL="${AUTO_UPDATE_REPO_URL:-$DEFAULT_REPO_URL}"
[[ -n "$REPO_URL" && ! "$REPO_URL" =~ [[:space:]] ]] || die "AUTO_UPDATE_REPO_URL in $CONF_FILE is invalid"

unit_exists "$SERVICE" || die "systemd unit $SERVICE.service not found"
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
((NEED_CONF)) && log "  write $CONF_FILE (AUTO_UPDATE_REPO_URL=$REPO_URL)"
log "  build $STAGING/releases/$TAG from $REPO_URL as $BUILD_USER (app keeps running)"
log "  pause ${TIMERS[*]:-no timers} and syncs; stop $SERVICE; copy data/price-checker.db*, .env$([[ -f "$LOGO_SRC" ]] && echo ' and public/kiosk-screensaver.png') into shared/"
log "  rename $APP_BASE -> $LEGACY (kept), $STAGING -> $APP_BASE"
log "  add drop-ins for: $SERVICE ${EXTRA_UNITS[*]-}; start $SERVICE and check health (undo automatically if anything fails)"
if [[ "$DRY_RUN" == 1 ]]; then
  log "DRY RUN: nothing changed"
  exit 0
fi

# --- Undo (one path for every failure once the timers are paused) -------------------------
# PHASE: none -> quiesced -> stopped -> moved-old -> moved-new -> dropins -> started -> done
PHASE=none
COMMITTED=0
WRITTEN_DROPINS=()
LEGACY_MODE="$(stat -c %a -- "$APP_BASE")"
SYNC_FLAG=""
BUILD_WORK=""
restart_timers() {
  local t
  for t in ${TIMERS[@]+"${TIMERS[@]}"}; do systemctl start "$t" || log "WARNING: could not restart $t"; done
}
# shellcheck disable=SC2317 # called from the EXIT trap
undo() {
  set +e
  log "ERROR: undoing the migration (failed in phase $PHASE)"
  local rank=0
  case "$PHASE" in
    quiesced) rank=1 ;; stopped) rank=2 ;; moved-old) rank=3 ;; moved-new) rank=4 ;; dropins | started) rank=5 ;;
  esac
  if ((rank >= 2)); then systemctl stop "$SERVICE"; fi
  if ((${#WRITTEN_DROPINS[@]})); then
    rm -f -- "${WRITTEN_DROPINS[@]}"
    systemctl daemon-reload
  fi
  if ((rank >= 4)); then
    mv -T -- "$APP_BASE" "$FAILED" && log "the new layout is kept in $FAILED"
  fi
  if ((rank >= 3)); then
    mv -T -- "$LEGACY" "$APP_BASE" || log "URGENT: could not rename $LEGACY back to $APP_BASE; do it by hand"
  fi
  chmod "$LEGACY_MODE" -- "$APP_BASE"
  rm -f -- "$STAGING/shared/state/sync-paused" "$FAILED/shared/state/sync-paused"
  local ok=1
  if ((rank >= 2)); then
    systemctl start "$SERVICE"
    wait_healthy "" || ok=0
  fi
  restart_timers
  rm -f -- "$MAINTENANCE_FLAG"
  if ((ok)); then
    log "undone: the old checkout runs again from $APP_BASE${PHASE:+ (failed phase: $PHASE)}; check: journalctl -u $SERVICE"
  else
    log "URGENT: undone, but the old app is not healthy either; check: systemctl status $SERVICE; journalctl -u $SERVICE"
  fi
}
# shellcheck disable=SC2317 # called from the EXIT trap
on_exit() {
  local rc=$?
  [[ -n "$BUILD_WORK" ]] && rm -rf -- "$BUILD_WORK"
  ((COMMITTED)) && return
  if [[ "$PHASE" == none ]]; then
    # Nothing stopped yet; only the checkout's permissions may have been narrowed.
    chmod "$LEGACY_MODE" -- "$APP_BASE" 2>/dev/null || true
    return
  fi
  undo
  ((rc != 0)) || rc=1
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
if ((NEED_CONF)); then
  install -d -m 755 -- "$(dirname -- "$CONF_FILE")"
  printf '%s\n' "# scripts/auto-update.sh settings only root may change. Parsed, never executed." \
    "AUTO_UPDATE_REPO_URL=$REPO_URL" \
    "# Deploy only tags signed with a key in the allowed-signers file (see docs/on-prem-deployment.md):" \
    "# AUTO_UPDATE_VERIFY_SIGNATURES=1" \
    "# AUTO_UPDATE_ALLOWED_SIGNERS=/etc/price-checker/allowed_signers" >"$CONF_FILE.tmp"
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
log "building $TAG ($HEAD_COMMIT) as $BUILD_USER while the app keeps running"
install -d -o "$BUILD_USER" -g "$BUILD_GROUP" -m 700 -- "$REL_TMP" "$BUILD_WORK" "$BUILD_WORK/home" "$BUILD_WORK/db"
git --git-dir="$STAGING/repo.git" archive --format=tar "$HEAD_COMMIT" | runuser -u "$BUILD_USER" -- tar -x -C "$REL_TMP" -f - ||
  die "could not unpack $TAG"
set +e
# shellcheck disable=SC2016 # $1 is expanded by the inner sh
timeout --kill-after=60 "$BUILD_TIMEOUT" \
  runuser -u "$BUILD_USER" -- env -i HOME="$BUILD_WORK/home" PATH="$BUILD_PATH" LANG=C.UTF-8 \
  NEXT_TELEMETRY_DISABLED=1 npm_config_cache="$BUILD_WORK/home/.npm" npm_config_update_notifier=false \
  SQLITE_PATH="$BUILD_WORK/db/build.db" \
  sh -c 'cd "$1" && npm ci --no-audit --no-fund && npm run build' build "$REL_TMP" 2>&1 | sed 's/^/migrate: build: /'
build_rc="${PIPESTATUS[0]}"
set -e
rm -rf -- "$BUILD_WORK"
BUILD_WORK=""
((build_rc == 0)) || die "the build failed (exit $build_rc); the live app was not touched ($STAGING is left for inspection)"
[[ -f "$REL_TMP/.next/BUILD_ID" ]] || die "the build produced no .next/BUILD_ID"
# Read-only for the app except .next/cache (next start's image cache).
rm -rf -- "$REL_TMP/.next/cache" "$REL_TMP/public/kiosk-screensaver.png"
mkdir -p -- "$REL_TMP/public"
# Releases before 1.3.0 write the logo into public/: link that to shared/ (final path).
ln -sfn -- "$APP_BASE/shared/public/kiosk-screensaver.png" "$REL_TMP/public/kiosk-screensaver.png"
printf '%s\n' "$HEAD_COMMIT" >"$REL_TMP/.release-commit"
chown_root -R "root:$APP_GROUP" "$REL_TMP"
chmod -R u+rwX,g+rX,g-w,o-rwx -- "$REL_TMP"
install -d -m 750 -- "$REL_TMP/.next/cache"
chown_root "$APP_USER:$APP_GROUP" "$REL_TMP/.next/cache"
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

fail_point copied
chown_root -R root:root "$STAGING/bin" "$STAGING/repo.git"
chown_root root:root "$STAGING" "$STAGING/releases" "$STAGING/shared/deploy.lock" "$STAGING/current"
rm -f -- "$STAGING/$STAGING_MARKER"
log "renaming $APP_BASE -> $LEGACY and $STAGING -> $APP_BASE"
mv -T -- "$APP_BASE" "$LEGACY" || die "could not rename $APP_BASE"
PHASE=moved-old
fail_point moved-old
mv -T -- "$STAGING" "$APP_BASE" || die "could not move $STAGING into place"
PHASE=moved-new
SYNC_FLAG="$APP_BASE/shared/state/sync-paused"
fail_point moved-new

write_dropin() { # unit, content
  install -d -m 755 -- "$SYSTEMD_DIR/$1.service.d"
  WRITTEN_DROPINS+=("$(dropin "$1")")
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
systemctl daemon-reload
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

Next (see "Automatic updates and release layout" in docs/on-prem-deployment.md): run the
first update attended (sudo AUTO_UPDATE=on $APP_BASE/bin/auto-update.sh), then set
AUTO_UPDATE=on in $APP_BASE/shared/.env and enable the timer. Remove $LEGACY once you are happy.
EOF
exit 0
