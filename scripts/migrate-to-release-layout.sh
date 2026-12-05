#!/usr/bin/env bash
# One-time conversion of a single-checkout install (/opt/pricechecker is a git checkout
# on a release tag) into the release-directory layout that scripts/auto-update.sh
# manages. Run it once, as root, from a checkout of the release that ships it:
#
#   sudo ./scripts/migrate-to-release-layout.sh --dry-run   # checks only, changes nothing
#   sudo ./scripts/migrate-to-release-layout.sh
#
# What it does (the old checkout is never deleted, only renamed aside):
#   1. refuses unless everything looks as expected (see "Preflight" below)
#   2. builds the first release from the tag the checkout is on, in a staging directory
#      next to it, while the app keeps running (build uses a throwaway SQLITE_PATH)
#   3. stops the app, copies the database (with -wal/-shm), .env and the kiosk logo into
#      shared/, renames the old checkout to /opt/pricechecker.pre-release-<stamp> and the
#      staging directory to /opt/pricechecker
#   4. adds systemd drop-ins (…service.d/10-release-layout.conf) that point the app, backup
#      and health-alert units at the new paths, and starts the app
#   5. checks /api/health; if it fails, undoes steps 3-4 by itself and restarts the old app
#   6. prints how to roll back by hand later
# Downtime is the database copy plus one app start. Running it again on a converted
# install only re-checks it.
#
# Environment (defaults in brackets): APP_BASE [/opt/pricechecker], APP_USER
# [pricechecker], SERVICE [price-checker], BACKUP_UNIT [price-checker-backup],
# HEALTH_UNIT [price-checker-health-alert], SYSTEMD_DIR [/etc/systemd/system],
# REPO_URL [the checkout's origin URL; must be fetchable by root, e.g. https],
# HEALTH_URL [http://127.0.0.1:3100/api/health], VERIFY_TIMEOUT [180],
# MAINTENANCE_FLAG [/run/price-checker/maintenance], BUILD_PATH [system PATH].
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
SERVICE="${SERVICE:-price-checker}"
BACKUP_UNIT="${BACKUP_UNIT:-price-checker-backup}"
HEALTH_UNIT="${HEALTH_UNIT:-price-checker-health-alert}"
SYSTEMD_DIR="${SYSTEMD_DIR:-/etc/systemd/system}"
HEALTH_URL="${HEALTH_URL:-http://127.0.0.1:3100/api/health}"
VERIFY_TIMEOUT="${VERIFY_TIMEOUT:-180}"
MAINTENANCE_FLAG="${MAINTENANCE_FLAG:-/run/price-checker/maintenance}"
BUILD_PATH="${BUILD_PATH:-/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin}"
DROPIN_NAME="10-release-layout.conf"
TAG_RE='^v(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)$'
STAMP="$(date +%Y%m%d-%H%M%S)"
STAGING="$APP_BASE.release-layout-staging"
LEGACY="$APP_BASE.pre-release-$STAMP"
STAGING_MARKER=".release-layout-staging"
NONROOT_TEST="${MIGRATE_ALLOW_NON_ROOT:-0}" # tests only: skip chown to root

[[ "$VERIFY_TIMEOUT" =~ ^[1-9][0-9]*$ ]] || die "VERIFY_TIMEOUT must be a positive integer"
if [[ "$(id -u)" != 0 && "$NONROOT_TEST" != 1 ]]; then die "run as root (sudo)"; fi
id "$APP_USER" >/dev/null 2>&1 || die "user $APP_USER does not exist"
APP_GROUP="$(id -gn "$APP_USER")"

as_app() { runuser -u "$APP_USER" -- "$@"; }
chown_root() { [[ "$NONROOT_TEST" == 1 ]] || chown "$@"; }
exists() { [[ -e "$1" || -L "$1" ]]; }
dropin() { echo "$SYSTEMD_DIR/$1.service.d/$DROPIN_NAME"; }
unit_exists() { systemctl cat "$1.service" >/dev/null 2>&1; }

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
wait_healthy() { # $1: expected version or empty
  local deadline=$((SECONDS + VERIFY_TIMEOUT))
  while :; do
    [[ -f "$MAINTENANCE_FLAG" ]] && touch -- "$MAINTENANCE_FLAG"
    probe
    if healthy && [[ -z "$1" || -z "$probe_version" || "$probe_version" == "$1" ]]; then
      log "health: HTTP $probe_code, status $probe_status${probe_version:+, version $probe_version}"
      return 0
    fi
    if ((SECONDS >= deadline)); then
      log "health check failed: HTTP $probe_code, status ${probe_status:-none}${probe_version:+, version $probe_version}"
      return 1
    fi
    sleep 5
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
for tool in git sqlite3 curl flock runuser systemctl du df stat install; do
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
REPO_URL="${REPO_URL:-$(as_app git -C "$APP_BASE" remote get-url origin 2>/dev/null || true)}"
[[ -n "$REPO_URL" ]] || die "no origin remote; set REPO_URL=https://github.com/<owner>/<repo>.git"
remote_refs="$(git ls-remote "$REPO_URL" "refs/tags/$TAG" "refs/tags/$TAG^{}" 2>/dev/null)" ||
  die "cannot read $REPO_URL as root (an ssh URL needs a key root does not have); set REPO_URL to the https URL"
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

db_kb="$(du -skL -- "$DB_SRC" | awk '{print $1}')"
app_kb="$(du -sk --exclude=./data --exclude=./backups -- "$APP_BASE" | awk '{print $1}')"
need_kb=$(((app_kb + db_kb) * 12 / 10 + 262144))
avail_kb="$(df -Pk -- "$(dirname -- "$APP_BASE")" | awk 'NR == 2 {print $4}')"
((avail_kb >= need_kb)) || die "not enough disk space: $((avail_kb / 1024)) MiB free next to $APP_BASE, need about $((need_kb / 1024)) MiB"

probe
healthy || die "the app is not healthy now (HTTP $probe_code, status ${probe_status:-none}); fix that first"

log "ok: $APP_BASE is on $TAG ($HEAD_COMMIT), health $probe_status, ${avail_kb} KiB free (need ~${need_kb})"
log "plan:"
log "  build $STAGING/releases/$TAG from $REPO_URL (app keeps running)"
log "  stop $SERVICE; copy data/price-checker.db*, .env$([[ -f "$LOGO_SRC" ]] && echo ' and public/kiosk-screensaver.png') into shared/"
log "  rename $APP_BASE -> $LEGACY (kept), $STAGING -> $APP_BASE"
log "  add drop-ins for: $SERVICE ${EXTRA_UNITS[*]}; start $SERVICE and check health (undo automatically if it fails)"
if [[ "$DRY_RUN" == 1 ]]; then
  log "DRY RUN: nothing changed"
  exit 0
fi

# --- Build the first release in a staging directory --------------------------------------
if exists "$STAGING"; then rm -rf -- "$STAGING"; fi
install -d -m 755 -- "$STAGING"
touch -- "$STAGING/$STAGING_MARKER"
install -d -m 755 -- "$STAGING/releases" "$STAGING/shared" "$STAGING/bin" "$STAGING/bin/lib"
install -d -o "$APP_USER" -g "$APP_GROUP" -m 700 -- "$STAGING/shared/data" "$STAGING/shared/pre-update" "$STAGING/shared/home"
install -d -o "$APP_USER" -g "$APP_GROUP" -m 755 -- "$STAGING/shared/public"
: >"$STAGING/shared/deploy.lock"
chmod 644 -- "$STAGING/shared/deploy.lock"

log "creating the repository mirror"
git init -q --bare "$STAGING/repo.git"
git --git-dir="$STAGING/repo.git" config remote.origin.url "$REPO_URL"
git --git-dir="$STAGING/repo.git" config remote.origin.fetch '+refs/heads/main:refs/heads/main'
git --git-dir="$STAGING/repo.git" config --add remote.origin.fetch '+refs/tags/*:refs/tags/*'
git --git-dir="$STAGING/repo.git" fetch -q --prune origin || die "git fetch from $REPO_URL failed"
[[ "$(git --git-dir="$STAGING/repo.git" rev-parse "refs/tags/$TAG^{commit}")" == "$HEAD_COMMIT" ]] ||
  die "$TAG in the mirror is not $HEAD_COMMIT"
git --git-dir="$STAGING/repo.git" merge-base --is-ancestor "$HEAD_COMMIT" refs/heads/main ||
  die "$TAG is not on main"

REL_TMP="$STAGING/releases/$TAG.tmp"
log "building $TAG (npm ci && npm run build) while the app keeps running"
git -c advice.detachedHead=false clone -q --no-hardlinks --depth 1 --branch "$TAG" "file://$STAGING/repo.git" "$REL_TMP" 2>/dev/null ||
  die "git clone of $TAG from the mirror failed"
mkdir -p -- "$REL_TMP/public"
# Releases before 1.3.0 write the logo into public/: link that to shared/ (final path).
ln -sfn -- "$APP_BASE/shared/public/kiosk-screensaver.png" "$REL_TMP/public/kiosk-screensaver.png"
chown -R -- "$APP_USER:$APP_GROUP" "$REL_TMP"
BUILD_DB_DIR="$(mktemp -d "${TMPDIR:-/tmp}/price-checker-build-XXXXXX")"
trap 'rm -rf -- "$BUILD_DB_DIR"' EXIT
chown -- "$APP_USER:$APP_GROUP" "$BUILD_DB_DIR"
# shellcheck disable=SC2016 # $1 is expanded by the inner sh
if ! as_app env -i HOME="$STAGING/shared/home" PATH="$BUILD_PATH" LANG=C.UTF-8 NEXT_TELEMETRY_DISABLED=1 \
  SQLITE_PATH="$BUILD_DB_DIR/build.db" \
  sh -c 'cd "$1" && npm ci --no-audit --no-fund && npm run build' build "$REL_TMP" 2>&1 | sed 's/^/migrate: build: /'; then
  die "the build failed; the live app was not touched ($STAGING is left for inspection)"
fi
[[ -f "$REL_TMP/.next/BUILD_ID" ]] || die "the build produced no .next/BUILD_ID"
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
mkdir -p -- "$(dirname -- "$MAINTENANCE_FLAG")"
echo "migrate-to-release-layout (pid $$)" >"$MAINTENANCE_FLAG"
trap 'rm -rf -- "$BUILD_DB_DIR"; rm -f -- "$MAINTENANCE_FLAG"' EXIT

restart_old() {
  systemctl start "$SERVICE" || true
  wait_healthy "" || log "WARNING: the old app is not healthy either; check: systemctl status $SERVICE"
}

log "stopping $SERVICE"
systemctl stop "$SERVICE"
if systemctl is-active --quiet "$SERVICE"; then restart_old; die "$SERVICE did not stop"; fi

log "copying the database, .env and logo into shared/"
copy_ok=1
for f in price-checker.db price-checker.db-wal price-checker.db-shm; do
  if exists "$APP_BASE/data/$f"; then as_app cp -p -- "$APP_BASE/data/$f" "$STAGING/shared/data/$f" || copy_ok=0; fi
done
check="$(as_app sqlite3 "$STAGING/shared/data/price-checker.db" "PRAGMA quick_check;" 2>&1 || true)"
[[ "$check" == "ok" ]] || copy_ok=0
if ! install -m 640 -- "$ENV_SRC" "$STAGING/shared/.env" || ! chown_root "root:$APP_GROUP" "$STAGING/shared/.env"; then
  copy_ok=0
fi
if [[ -f "$LOGO_SRC" ]]; then
  install -o "$APP_USER" -g "$APP_GROUP" -m 644 -- "$LOGO_SRC" "$STAGING/shared/public/kiosk-screensaver.png" || copy_ok=0
fi
if ((!copy_ok)); then
  restart_old
  die "copying into shared/ failed (quick_check: $(printf '%s' "$check" | head -n 2)); the old app was restarted unchanged"
fi

chown_root -R root:root "$STAGING/bin" "$STAGING/repo.git"
chown_root root:root "$STAGING" "$STAGING/releases" "$STAGING/shared" "$STAGING/shared/deploy.lock" "$STAGING/current"
rm -f -- "$STAGING/$STAGING_MARKER"
log "renaming $APP_BASE -> $LEGACY and $STAGING -> $APP_BASE"
mv -T -- "$APP_BASE" "$LEGACY" || { restart_old; die "could not rename $APP_BASE"; }
if ! mv -T -- "$STAGING" "$APP_BASE"; then
  mv -T -- "$LEGACY" "$APP_BASE"
  restart_old
  die "could not move $STAGING into place; the old checkout is back and restarted"
fi

write_dropin() { # unit, content
  install -d -m 755 -- "$SYSTEMD_DIR/$1.service.d"
  printf '%s\n' "# Written by scripts/migrate-to-release-layout.sh on $STAMP: run from the release" \
    "# layout. Delete this file and run 'systemctl daemon-reload' to undo." "$2" >"$(dropin "$1")"
  chmod 644 -- "$(dropin "$1")"
}
write_dropin "$SERVICE" "[Service]
WorkingDirectory=$APP_BASE/current
EnvironmentFile=
EnvironmentFile=-$APP_BASE/shared/.env
Environment=SQLITE_PATH=$APP_BASE/shared/data/price-checker.db
Environment=KIOSK_LOGO_PATH=$APP_BASE/shared/public/kiosk-screensaver.png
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

log "starting $SERVICE on $TAG"
systemctl start "$SERVICE" || true
if wait_healthy "${TAG#v}"; then
  log "done: $SERVICE runs $APP_BASE/current -> releases/$TAG; the old checkout is $LEGACY"
  print_rollback_recipe "$LEGACY"
  cat <<EOF

Next: set AUTO_UPDATE in $APP_BASE/shared/.env and install the update timer, see
"Automatic updates and release layout" in docs/on-prem-deployment.md. Remove $LEGACY once you are happy.
EOF
  exit 0
fi

# --- Undo --------------------------------------------------------------------------------
log "ERROR: the app is not healthy on the new layout; undoing the switch"
FAILED="$APP_BASE.failed-release-layout-$STAMP"
systemctl stop "$SERVICE" || true
rm -f -- "$(dropin "$SERVICE")" "$(dropin "$BACKUP_UNIT")" "$(dropin "$HEALTH_UNIT")"
systemctl daemon-reload
mv -T -- "$APP_BASE" "$FAILED"
mv -T -- "$LEGACY" "$APP_BASE"
systemctl start "$SERVICE" || true
if wait_healthy ""; then
  log "undone: the old checkout runs again from $APP_BASE; the failed layout is kept in $FAILED (check: journalctl -u $SERVICE)"
else
  log "URGENT: undone, but the old app is not healthy either; check: systemctl status $SERVICE; journalctl -u $SERVICE"
fi
exit 1
