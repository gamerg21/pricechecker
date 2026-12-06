#!/usr/bin/env bash
# Nightly SQLite backup for Price Checker (see deploy/price-checker-backup.timer).
#
#   1. sqlite3 "<db>" "VACUUM INTO '<dir>/price-checker-YYYYmmdd-HHMMSS.db'"  (online:
#      one read transaction on a consistent snapshot, so writers in WAL mode carry
#      on and the copy never restarts because of them)
#   2. PRAGMA quick_check on the copy (must print "ok")
#   3. gzip the copy and verify the archive
#   4. copy the kiosk logo (KIOSK_LOGO_PATH) alongside it, if present (a failure
#      here only warns: the database backup is what matters)
#   5. keep the newest BACKUP_KEEP of each
#   6. optionally rsync the newest files to BACKUP_REMOTE
#
# Environment:
#   APP_DIR        app directory (default: the parent of this script's directory)
#   SQLITE_PATH    database file (default: $APP_DIR/data/price-checker.db)
#   KIOSK_LOGO_PATH  uploaded kiosk logo (default: $APP_DIR/public/kiosk-screensaver.png)
#   BACKUP_DIR     destination directory (default: $APP_DIR/backups)
#   BACKUP_KEEP    how many backups to keep (default: 14)
#   BACKUP_REMOTE  optional rsync destination, e.g. backup@nas:/srv/backups/price-checker
#                  (uses ssh with BatchMode, so set up key-based login first)
#
# Requires: sqlite3, gzip (and rsync for BACKUP_REMOTE). Exits non-zero on any
# failure so the systemd unit shows as failed.
set -euo pipefail
umask 077 # the database holds admin password hashes

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
APP_DIR="${APP_DIR:-$(dirname "$SCRIPT_DIR")}"
DB="${SQLITE_PATH:-$APP_DIR/data/price-checker.db}"
BACKUP_DIR="${BACKUP_DIR:-$APP_DIR/backups}"
BACKUP_KEEP="${BACKUP_KEEP:-14}"
BACKUP_REMOTE="${BACKUP_REMOTE:-}"
SCREENSAVER="${KIOSK_LOGO_PATH:-$APP_DIR/public/kiosk-screensaver.png}"

log() { echo "backup-db: $*"; }
fail() {
  echo "backup-db: ERROR: $*" >&2
  exit 1
}

[[ "$BACKUP_KEEP" =~ ^[1-9][0-9]*$ ]] || fail "BACKUP_KEEP must be a positive integer (got '$BACKUP_KEEP')"
command -v sqlite3 >/dev/null || fail "sqlite3 not found (apt install sqlite3)"
command -v gzip >/dev/null || fail "gzip not found"
[[ -f "$DB" ]] || fail "database not found: $DB"
mkdir -p "$BACKUP_DIR"

stamp="$(date +%Y%m%d-%H%M%S)"
dest="$BACKUP_DIR/price-checker-$stamp.db"
[[ -e "$dest" || -e "$dest.gz" ]] && fail "backup already exists: $dest"
# SQL string literal: double any single quote in the path.
sq="'"
dest_sql="'${dest//$sq/$sq$sq}'"

finished=0
cleanup() {
  # Remove a half-written copy if anything before the gzip check failed.
  if [[ "$finished" != 1 ]]; then
    rm -f -- "$dest" "$dest.gz" "$dest-wal" "$dest-shm"
  fi
}
trap cleanup EXIT

started=$SECONDS
log "backing up $DB -> $dest.gz"
# .timeout waits for a busy lock instead of failing. VACUUM INTO writes a compacted
# copy from a single read snapshot.
sqlite3 -cmd ".timeout 30000" "$DB" "VACUUM INTO $dest_sql" || fail "sqlite3 VACUUM INTO failed"

# Make sure the copy is a single self-contained file (no -wal/-shm siblings). The app
# switches it back to WAL when it opens a restored copy.
sqlite3 "$dest" "PRAGMA journal_mode=DELETE;" >/dev/null || fail "could not set journal mode on the copy"
# Some builds (e.g. macOS) leave an empty -shm behind; the copy no longer uses it.
rm -f -- "$dest-wal" "$dest-shm"
check="$(sqlite3 "$dest" "PRAGMA quick_check;" 2>&1)" || fail "quick_check could not run: $check"
[[ "$check" == "ok" ]] || fail "quick_check on the copy failed: $(printf '%s' "$check" | head -n 5)"

gzip "$dest" || fail "gzip failed"
gzip -t "$dest.gz" || fail "gzip archive is corrupt: $dest.gz"
finished=1
size="$(wc -c <"$dest.gz" | tr -d ' ')"
log "ok: $dest.gz ($size bytes, $((SECONDS - started)) s)"

shot=""
if [[ -f "$SCREENSAVER" ]]; then
  if cp -p "$SCREENSAVER" "$BACKUP_DIR/kiosk-screensaver-$stamp.png"; then
    shot="$BACKUP_DIR/kiosk-screensaver-$stamp.png"
    log "copied screensaver logo -> $shot"
  else
    # Not fatal: retention and the off-site copy of the database still run.
    rm -f -- "$BACKUP_DIR/kiosk-screensaver-$stamp.png"
    echo "backup-db: WARNING: could not copy $SCREENSAVER; continuing without it" >&2
  fi
fi

# Retention: names sort chronologically, so keep the last BACKUP_KEEP of each kind.
prune() {
  local pattern="$1"
  local -a files=()
  while IFS= read -r f; do files+=("$f"); done < <(find "$BACKUP_DIR" -maxdepth 1 -type f -name "$pattern" | sort)
  local excess=$((${#files[@]} - BACKUP_KEEP))
  local i
  for ((i = 0; i < excess; i++)); do
    rm -f -- "${files[$i]}"
    log "pruned ${files[$i]}"
  done
}
prune 'price-checker-*.db.gz'
prune 'kiosk-screensaver-*.png'

if [[ -n "$BACKUP_REMOTE" ]]; then
  command -v rsync >/dev/null || fail "BACKUP_REMOTE is set but rsync is not installed"
  to_send=("$dest.gz")
  [[ -n "$shot" ]] && to_send+=("$shot")
  rsync -a --partial -e "ssh -o BatchMode=yes -o ConnectTimeout=20" "${to_send[@]}" "${BACKUP_REMOTE%/}/" ||
    fail "rsync to BACKUP_REMOTE failed"
  log "copied newest backup to BACKUP_REMOTE"
fi
