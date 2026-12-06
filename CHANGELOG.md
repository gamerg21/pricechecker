# Changelog

## 1.3.0 - 2026-12-05

Safe, fully automatic nightly updates for the on-prem VM.

### Added
- **Release-directory layout.** Each release lives in `/opt/pricechecker/releases/<tag>` (source, `node_modules` and build), owned `root:pricechecker` and read-only for the app except `.next/cache`; `current` and `previous` link to the running release and the one before it. State that must survive updates is in `/opt/pricechecker/shared/` (`root:pricechecker 750`): `.env`, `data/` (the database), `public/` (the kiosk logo), `pre-update/` (database copies), `state/` (switch journal, sync-pause flag). A root-only mirror of the repository (`repo.git`) and root-owned copies of the ops scripts (`bin/`) let the root updater run only root-owned code.
- **Build user** `pricechecker-build` (no login, no home, not in the app's group): releases are built as this user from a `git archive` of the tag's commit, with a per-build npm cache and a throwaway `SQLITE_PATH`, both deleted afterwards. It cannot read `shared/` or other releases. It is listed in `/etc/cron.deny` and `/etc/at.deny` (created if missing, existing lines kept); an `/etc/cron.allow` or `/etc/at.allow` that lists it is refused (it would decide over the deny file). Its crontab (the spool file itself, which `crontab -u` will not touch for a denied user) and `at` jobs are removed before and after every build and must be confirmed gone, or the build fails; `at` jobs count as gone only when `atq` listed successfully before and after the removal. It may not be root or the app user.
- `scripts/migrate-to-release-layout.sh`: one-time, idempotent conversion of a single-checkout install, with `--dry-run`, run attended. It refuses on anything unexpected (not on a release tag, local changes, unit running elsewhere, `.env` setting `SQLITE_PATH`/`KIOSK_LOGO_PATH`, `BACKUP_DIR` unset or inside the app directory, low disk, unhealthy app, running backup). It creates the build user and `/etc/price-checker/auto-update.conf`, builds the first release from the current tag as the build user while the app runs, then pauses the backup and health-alert timers and syncs, stops the app, copies the database (with `-wal`/`-shm`), `.env`, logo and `.ssh` into `shared/`, renames the old checkout aside (never deletes it), adds systemd drop-ins for the app (including `SYNC_PAUSE_FILE` and the boot gating `ExecCondition=`), backup and health-alert units, installs `price-checker-auto-update.service` and the boot-time `price-checker-update-resume.service` (enabled) unless they exist, starts the app and checks health (3 consecutive probes). The build is checked like the updater's (below) and the app user must read the release through `current` before anything is stopped. Any failure after the stop, including Ctrl-C, SIGTERM or a lost session, runs one undo that decides from what is on disk (its units removed, paths renamed back, timers restored) and reports success only when the old checkout runs again and is healthy (exit 2 otherwise). It refuses `AUTO_UPDATE=on` without tag signatures (as the updater does). It prints a rollback recipe.
- `scripts/auto-update.sh` with `deploy/price-checker-auto-update.{service,timer}.example` (nightly at 03:30 plus up to 10 minutes, no catch-up at boot). `AUTO_UPDATE=on|notify|off` (default `off`) and `AUTO_UPDATE_PIN` in `shared/.env`; repository URL and tag signature checks only from the root-owned `/etc/price-checker/auto-update.conf`. It takes an exclusive `flock` (shared with the backup unit) and only then reads the current state; picks the highest stable `vX.Y.Z` tag above the running one that is on `main`, not rolled back before, at most the pin, SSH-signed by an allowed key (when checked) and with the tag's version in `package.json` (tags failing any of these are skipped, so a lower valid tag still goes out), never a downgrade; removes leftovers of an interrupted build, then checks tools, disk on each filesystem (release + 2 × database and WAL) and health; builds `releases/<tag>.tmp` as the build user under `timeout --kill-after` (whole process group), refuses the build if a build-user process is still running afterwards, strips extended ACLs (`setfacl -b -k`, not following links), refuses a file hard-linked to a name outside the release (links inside it, which `npm ci` creates, are accepted; requires `fs.protected_hardlinks=1`), makes the tree root-owned without following links and refuses it if a path root writes to is a symlink, then flushes it to disk (`syncfs`) before it is renamed into `releases/`; checks the disk again, pauses syncs and alerts, stops the app, copies the database with `VACUUM INTO` (+ `quick_check`, size, sha256 and schema recorded), switches `current` atomically, starts the app and verifies `/api/health` (a healthy answer within 3 minutes, then 3 consecutive ones 20 s apart, each with the tag's version). On failure it switches back, stages the pre-update copy and checks it (`quick_check`, sha256) and fsyncs it before touching the live files, moves the failed version's database files aside, renames the copy into place, fsyncs it with the data and failed-update directories (a failure holds the rollback with the app stopped), verifies again and notifies; if that fails too it sends an urgent alert and keeps the journal. Rolled-back tags are skipped until `--retry-failed` or a newer tag. Keeps 3 releases (always current and previous), 3 database copies and 2 failed-update directories. Ops scripts in `bin/` are installed from the same commit the release was built from. Build, preflight and fetch failures alert once per tag and reason (counted as sent only when the webhook answered 2xx, so a failed POST is retried by the next run; the notify-mode announcement likewise). Also `--dry-run` (changes nothing; fetches into a throwaway repository) and `--rollback` (code back to `previous`, abandoned tag skipped from then on). Messages go through the same webhook/ntfy settings as the health alerts.
- **Signed tags for automatic updates.** `AUTO_UPDATE_ALLOWED_SIGNERS` in the root config turns signature checks on by default. Only SSH signatures count: a tag with any other signature block (PGP, X.509) is skipped and gpg is never called, so a key in root's keyring cannot validate a tag. A signature counts only on an annotated tag object whose own `tag` name is the tag being deployed and which points at a commit. `AUTO_UPDATE=on` without them is refused (alerted once) unless the config says `AUTO_UPDATE_ALLOW_UNSIGNED=1`.
- **Crash-safe switch.** Every step of a switch is recorded in `shared/state/switch-in-progress` (written atomically with fsync of the file and its directory; phases `stopped`, `snapshotted`, `switched`, `started`, `verified`, `committed` and the rollback phases). `switched`, `started`, `committed` and `rb-started` are written before their step; a failed journal write aborts a switch that has not started and holds one that has (urgent alert, exit 2). `current` is repointed by a rename followed by an fsync of its directory; either failing aborts or holds the switch (a rollback included). The journal is removed by unlink, then an fsync of `shared/state`, and only then is the start permit removed; a removal that fails or may not be on disk holds the switch with an urgent alert (after a finished rollback whose unlink went through but whose fsync failed, the alert says the rollback is done and not to run `--rollback`). A manual `--rollback` whose `current` fsync fails holds as well (journal and permit kept, urgent alert, exit 2); its journal goes only once `current` is on disk and the target verified healthy. The next run, `--rollback` or `--resume` finishes an interrupted switch under the lock, even with `AUTO_UPDATE=off`: `current` on the new release counts as switched whatever the journal says; a release interrupted after `verified` is committed if still healthy, otherwise rolled back with its database like any uncommitted switch; a committed one only goes forward (the release tree and `current` are flushed to disk before `committed` is written; on resume `current` is pointed back at it if needed; a `current` link lost in a crash is recreated from the journal when the release it names is intact, otherwise the run refuses, the app restarted and verified, and an unhealthy committed release is held with an urgent alert, never rolled back automatically); a failed journal write while resuming, or once `current` points at the new release, holds the switch instead of aborting it; a staged rollback copy is checked again before it is used and staged again from the pre-update copy if it fails; the failed version's `-wal`/`-shm` are moved aside before its database; a database the journal says is restored is checked (read-only `quick_check`, schema, and size and sha256 until the old release opened it) and restored again if it does not match. The service is stopped before every restart.
- **Boot gating and the start permit.** While the journal exists, the app's unit starts only with the updater's start permit `/run/price-checker/updater-start` (`UPDATER_START_FLAG`): its `ExecCondition=` (in `deploy/price-checker.service.example`, copied into the migration's drop-in) runs as root and allows a start when there is no journal, when the permit names a live process (PID and start time) with `/opt/pricechecker/bin/auto-update.sh` as one exact argument (the updater refuses to run, except `--dry-run`, unless invoked by that full path), or when it is a hold permit whose journal sha256 still matches; anything else, including an unreadable `shared/state`, is skipped. Only the run that holds the lock and owns the switch writes the permit (never a dry run or a run waiting for the lock); it stays while that run owns the switch, so `Restart=` works during verification, and only that run removes it. A run that dies mid-switch leaves a dead-PID permit, so nothing restarts the app until the switch is resumed; a deliberate hold with the app running leaves a hold permit, so crash restarts continue until the journal changes or the machine reboots. A start the unit skips counts as a failed start, and so does a crash during verification: the unit's `MainPID` and `NRestarts` are recorded before the start (a stop during a crash loop's `RestartSec` wait keeps `NRestarts` and so does the next start, so a stopped unit with a count above 0 is `systemctl reset-failed` first and must then read 0) and after it (no running `MainPID` then, no reading, or an `NRestarts` other than 0, or than the unchanged count of the same process, fails the verification: a restart before the first read) and must not change until `verified` is journalled, so a release that `Restart=` brought back still fails; the baseline and the pre-start count are written into the journal with the boot id, and a resume in the same boot rolls back a release that stopped or restarted since, or whose baseline is missing or incomplete (each field checked on its own, so a partial baseline rolls back instead of making the journal unreadable) whatever runs now, while after a reboot the resume's own start is watched. When the app cannot be stopped, the permit is written again (a hold there leaves a hold permit), so the running app keeps its crash restarts. `deploy/price-checker-update-resume.service.example`: at boot, once the network is up and only when the journal exists, runs `auto-update.sh --resume`, which starts the right release (installed and enabled by the migration). It is not ordered against the app, since `Before=` would deadlock with the app start it performs. `--resume` only resolves a pending switch; any non-zero exit of it sends one urgent alert, except after a completed rollback (journal gone), a clean abort before the switch (old release verified, journal removal on disk) or a configuration-error exit once the switch was resolved, which have their own alerts. The updater refuses to switch unless the resume unit is enabled for boot (`is-enabled` = `enabled` and its `multi-user.target.wants` link; `static`, `linked` and runtime enables do not count) and the app unit has the current gate: no `daemon-reload` pending (`NeedDaemonReload=no`), and in its unit files (`FragmentPath` and each of `DropInPaths`, read directly in that order as systemd parses them, an empty `ExecCondition=` resetting) exactly one `ExecCondition=` in effect, alone on one physical line (not built from continued lines) and byte for byte the example's one-line gate (`g=price-checker-start-gate-v2`) with this install's state, journal, permit and updater paths, and loaded with exactly that argv (`/bin/sh` as root, `ExecConditionEx` flags exactly `privileged`), so a gate on a lookalike path, a split or re-spaced script, or a second gate in a drop-in is refused; the example's gate is one line; the migration always enables the resume unit, also one that already existed. Both updater units restart a run killed by a signal or a timeout (`Restart=on-abnormal`, at most 3 an hour).
- **Sync pause during a switch.** `SYNC_PAUSE_FILE`: while that file exists and is less than 30 minutes old, `POST /api/sync/products` answers 503 with `Retry-After: 300` (after the API key check), writes nothing and logs one activity row with outcome `paused`. Kiosk lookups, health and admin are unaffected. Unset (default), there is no pause. The gate fails closed: a flag or journal that cannot be checked (any error but "no such file") pauses syncs. `/api/health` reports its effect, no paths (`syncGate`: `enabled`, `paused`, `pathsSha256` = sha256 of the resolved flag and journal paths); the updater refuses to switch unless the running app reports it on the expected paths (a release before 1.3.0 reports none) and the unit's own `Environment=` (as loaded) sets the same paths for the next start: `SYNC_PAUSE_FILE` and `SYNC_PAUSE_JOURNAL` count only from there, and environment files are not parsed: an `EnvironmentFile=` that contains `SYNC_PAUSE_` anywhere (comments included), a required one that cannot be read, a globbed path, an `UnsetEnvironment=` naming either key, or an empty value is refused. That environment is checked again after the build and right before the new release starts (a mismatch there rolls back without starting it), and the new release must report the gate on the same paths, with `paused: true`, during verification. Syncs are also paused, whatever the flag's age, while the switch journal exists (`SYNC_PAUSE_JOURNAL`, default `switch-in-progress` next to the flag). The updater and the migration create the flag before stopping the app and remove it only after a commit or a completed rollback is journalled, so a rollback never drops syncs received while the new release was being verified or while an interrupted switch was pending.
- `scripts/lib/notify.sh`: the webhook/ntfy sending code, now shared by `health-alert.sh` and `auto-update.sh` (URL and token still passed to curl on stdin; newline/CR refused).
- `scripts/health-alert.sh` skips its check, leaving its state untouched, while the maintenance flag `/run/price-checker/maintenance` is fresh (`MAINTENANCE_FLAG`; stale after `MAINTENANCE_MAX_AGE_MIN`, default 30 minutes). Otherwise its behaviour is unchanged.
- `KIOSK_LOGO_PATH`: where the uploaded kiosk logo is stored (default `public/kiosk-screensaver.png`, as before). The kiosk and the settings page load it from the new `/api/kiosk-logo`, which reads the file on each request (served with its real content type), so a first upload no longer needs a restart to show. `scripts/backup-db.sh` copies the logo from `KIOSK_LOGO_PATH` too.
- `/api/health` reports the running `version` and its sync gate (`syncGate`: `enabled`, `paused`, `pathsSha256`).
- Docs: "Automatic updates and release layout" (§10 of docs/on-prem-deployment.md): security model (tag-push rights amount to root on the VMs; protect tags and `main` on GitHub), layout and users, a staged rollout (attended migration, attended first update, then the timer), how updates work, downtime and what a rollback can lose, syncs during a switch (Celigo errors expected in that window), crash safety and the boot unit, settings, tag signatures (required before `AUTO_UPDATE=on`), logs, pausing, updating now, pinning, manual rollback, and a "Releasing" note for maintainers (a `vX.Y.Z` tag on `main` ships that night).

### Changed
- The example units in `deploy/` use the release layout: the app runs from `/opt/pricechecker/current` with `SQLITE_PATH`, `KIOSK_LOGO_PATH` and `SYNC_PAUSE_FILE` in `shared/`; the backup and health-alert units run the root-owned scripts in `/opt/pricechecker/bin`, read `shared/.env`, and the backup waits on the deploy lock (`flock -w 2700`, `TimeoutStartSec=75min`).
- Backup, restore and rollback paths in docs/on-prem-deployment.md now point at `shared/`; the restore holds the deploy lock for its whole root shell.
- `APP_VERSION` moved to `src/lib/version.ts` and is read from `package.json`, so a release bumps only `package.json` and `package-lock.json`.

### Notes
- No schema change and no migration.
- Single-checkout installs keep working unchanged (`KIOSK_LOGO_PATH` defaults to the old location, `SYNC_PAUSE_FILE` is unset). To get automatic updates, run the migration once (docs/on-prem-deployment.md §10); the first release it creates is the tag the checkout is on, and the first (attended) update then brings it to 1.3.0.
- New prerequisites for the release layout: the `acl` package (`setfacl`) and `fs.protected_hardlinks = 1` (the Ubuntu/Debian default); no `/etc/cron.allow` or `/etc/at.allow` that lists the build user. A custom app unit must carry the `ExecCondition=` line of `deploy/price-checker.service.example` unchanged except for the paths, on one line and as its only `ExecCondition=`, and `price-checker-update-resume.service` must stay enabled (`systemctl enable`). Run the updater only as `/opt/pricechecker/bin/auto-update.sh`. `SYNC_PAUSE_FILE`/`SYNC_PAUSE_JOURNAL` must be set with `Environment=` in the unit (the release layout does), and no environment file of the unit (`.env` included) may contain `SYNC_PAUSE_` at all, not even in a comment (docs/on-prem-deployment.md, "Syncs during a switch", shows how to move it); `EnvironmentFile=` paths must not use globs. After editing a unit file, run `systemctl daemon-reload` before the next update. If `at` is installed, `atq` must work as root.
- With a switch journal pending, an invalid configuration (`AUTO_UPDATE`, tuning values, alert settings, root config) no longer stops the recovery: the run warns, resolves the switch with safe defaults, alerts, and then exits with the configuration error (1), also after a successful recovery or a resumed manual rollback.
- During an update Celigo sees 503 (sync paused) and 502 (app stopped) answers for a few minutes; it retries them.
- Previous release: `v1.2.1`

## 1.2.1 - 2026-12-05

Fixes from a review of 1.2.0.

### Fixed
- The database is opened with a 30 s `busy_timeout` (was better-sqlite3's default 5 s), set before any startup migration. Parallel `next build` workers or a running app writing during the migrations (which can build an index over `api_activity`) no longer hit `SQLITE_BUSY` as easily. The deploy docs now say to stop the app during the build and first start after an upgrade.
- Restore step 4 and both rollback blocks in docs/on-prem-deployment.md now fail the post-start health check unless the answer is HTTP 200 with status `ok` or `degraded` (`curl -fsS`, status read with jq or, without it, sed), and say what to check when it fails. Before, any answer, including a 503 `down`, passed.

### Changed
- The barcode-conflict list on `/admin/data-quality` runs its query once per page view: the total comes from `COUNT(*) OVER ()` in the same pass instead of a second run of the CTE and its `json_each`. Results and order are unchanged.
- The conflict window for sync rows (single-record and batch, `/api/sync/products`) is capped at the success/info activity retention, since older sync rows are pruned. CSV-import conflicts are admin audit rows, kept at least 365 days, so they keep the requested window (capped at the audit retention). The page notes which window applied to which source when either is shorter than the one requested.

### Notes
- Docs: next to the 9 MB CSV upload limit, a full catalog export of about 41k items measured about 5.4 MB.
- No schema change and no migration.
- Previous release: `v1.2.0`

## 1.2.0 - 2026-11-28

Data quality and operations: find items the sync silently misses, see price changes, and get told when sync stops.

### Added
- Health degrades when most sync calls in the last hour are rejected as unusable records (`HEALTH_REJECTED_RATE_THRESHOLD`, default 0.5, with the same minimum-request floor), so a broken field mapping alerts within the hour.
- Health alerts support `ALERT_AUTH_TOKEN` (bearer token, e.g. for a protected ntfy topic) and send ntfy title/priority/tags headers in `text` format.
- **NetSuite compare report** (`/admin/data-quality/compare`, `POST /api/admin/compare-csv`). Upload a full NetSuite item export (the same CSV the importer accepts) to compare it with the catalog by NetSuite id, with the UPC as secondary key. Lists: in the export but missing locally, local but not in the export (likely inactive or removed), retail or wholesale price differences, UPC mismatches for the same id, UPCs shared by more than one id in the export, and rows with no UPC or price. Placeholder UPCs (`0`, `NO UPC`) are their own category and never count as UPC mismatches. Shared-UPC and duplicate-id diagnostics use every raw row; the per-id comparison uses the row the importer would keep, and the losing rows of a repeated id are listed with their own UPC and price. Shows counts and the first 200 rows of each list, with a CSV download of the full list. It is a dry run: it writes no products. Only the latest summary is stored, and every run is audited. 9 MB limit, same as the importer (kept under the proxy's 10 MiB request cap so a file at the limit still arrives whole): a larger upload gets 413 from its Content-Length before the handler reads the body. One compare runs at a time; a concurrent request gets 429.
- **Data-quality page** (`/admin/data-quality`, in the nav): barcode conflicts grouped by UPC (from `barcode_reassigned`, `merged` and `skipped_stale` single-record sync outcomes, plus the `barcodeConflicts` recorded on batch syncs and CSV imports, which keep only the first 25 or 100 per request) with the item ids involved, the current holder and NetSuite links; products priced $0 or less; products not seen in N days (`?days=`, default 30); the latest compare summary; and recent price changes, filterable by NetSuite id or barcode.
- **Price history.** New table `product_price_history`. A row is written in the same transaction as the upsert whenever a sync or CSV import changes the retail or wholesale price of an existing product (including when a shared UPC moves to another item; a merge records the barcode's change from the deleted holder's price, plus the item's own change when that is a different transition). It is never pruned. The admin products table links each product to its history.
- `products.last_seen_at`: set on every create, update or merge from sync or CSV, and bumped (with nothing else written) when a stale record is skipped for an item that already has a row.
- **Health endpoint** `GET /api/health` (unauthenticated, aggregate numbers only): `{status: ok|degraded|down, checks: {db, lastSuccessfulSyncAgeMin, errorRate1h, errorRate24h, dbSizeBytes}, reasons, checkedAt}`. It reports `degraded` when the last HTTP 200 sync call of any kind is older than `HEALTH_SYNC_STALE_MINUTES` (default 1440), when the 1-hour sync error rate is above `HEALTH_ERROR_RATE_THRESHOLD` (default 0.2) over at least `HEALTH_ERROR_RATE_MIN_REQUESTS` (default 20) calls, or when there were more than `HEALTH_UNAUTHORIZED_THRESHOLD` (default 100) unauthorized sync attempts in the last hour. The error rate leaves out rejected source records and unauthorized (401) calls. Any unauthorized attempts are listed in `reasons` as information, even when the status is `ok`. It returns HTTP 503 with `down` when the database can't be read. The dashboard shows the status.
- `scripts/health-alert.sh`, plus an example systemd service and 5-minute timer. It posts `{"text": ...}` (or plain text for ntfy-style endpoints) to `ALERT_WEBHOOK_URL` only when the status changes. A change to degraded or down must be seen on `ALERT_CONFIRM_RUNS` consecutive checks (default 2) before it is alerted; recovery alerts at once. The probe retries 3 times (5 s apart, also on connection refused). Only an HTTP 200, or a 503 whose body says `down`, is trusted; any other answer (5xx, unreachable) counts as down whatever the body says. The webhook URL and token are passed to curl on stdin, never in argv; backslashes and quotes in them are escaped, and a newline or CR is refused (exit 1). Without a webhook it only logs.
- `scripts/backup-db.sh`, plus an example systemd service and nightly timer. It makes an online copy with `sqlite3 "VACUUM INTO '…'"` (one read snapshot, so writers carry on and the copy never restarts), runs `PRAGMA quick_check`, gzips and verifies the copy, copies the screensaver logo (a failed logo copy only warns), keeps the newest `BACKUP_KEEP` (default 14), and can rsync to `BACKUP_REMOTE`. It exits non-zero on failure. The example unit stops a backup after 30 minutes (`TimeoutStartSec=30min`). The restore procedure in docs/on-prem-deployment.md stops the app, decompresses into a private `mktemp -d` directory under `umask 077`, moves the live database and its `-wal`/`-shm` into a unique rollback directory (aborting if a move fails), and shows how to roll back.
- Dashboard tiles for health and the last NetSuite compare, and a Data quality card.

### Changed
- Sync and CSV-upload activity details include `priceChangeCount`. Response bodies are unchanged.
- Product upserts run in an `IMMEDIATE` transaction, so overlapping writers wait for the lock instead of failing with `SQLITE_BUSY`.
- The admin header switches to the full navigation bar at the `xl` breakpoint (it has eight links now). Narrower screens use the menu button.

### Notes
- First start runs a migration: it adds `products.last_seen_at` (metadata-only), backfills it once with an UPDATE of every product (to the upgrade time, so the "not seen" list stays empty for its first N days), creates `product_price_history` and its indexes, and adds two small partial indexes. One of them, on `api_activity`, scans that table once. Back up the database first.
- The sync is a delta. "Not seen in N days" therefore also lists items that simply haven't changed in NetSuite; use the compare report to tell which ones are really gone.
- `/api/health` must stay LAN-only. The example nginx site exposes only `/api/sync/products`.
- The backup script needs the `sqlite3` CLI (`apt install sqlite3`).
- Previous release: `v1.1.1`

## 1.1.1 - 2026-11-28

Security and data-integrity fixes from a multi-reviewer audit of the admin side.

### Security
- Every admin API route (CSV import, logo upload, kiosk settings, product list) and admin page now re-checks the signed-in account. In 1.1.0, CSV import, logo upload, kiosk settings and the product list only checked the session token, so a removed admin could keep using them.
- Removing an admin or changing their password now ends that account's existing sessions everywhere.
- Admin sessions expire after 12 hours of inactivity (was the 30-day default). The limit is shared by the edge proxy, which re-issues the session cookie on each admin request.
- Failed sign-ins are throttled (5 per username, plus a best-effort 20 per IP, in 15 minutes) on both the login page and the direct credentials endpoint, including parallel attempts; every attempt is audited. Throttled attempts don't extend the lockout.
- Unknown usernames take as long to reject as wrong passwords, so valid usernames can't be discovered by timing.
- `/api/sync/products` fails closed: a production server without `SYNC_API_KEY` rejects syncs with `503` instead of accepting unauthenticated writes. Keys are compared in constant time.
- Screensaver logo uploads accept only PNG, JPEG, or WEBP, checked by file signature; SVG is no longer accepted.
- Admin audit rows (successful sign-ins, user and settings changes, imports) are kept at least 365 days regardless of the activity retention setting. Failed, throttled and rejected sign-ins follow the normal error retention.

### Fixed
- A record with a missing, malformed (blank, `N/A`, `1.2.3`, `1e2`) or negative retail price is rejected with reason `missing: price` instead of being stored as $0.00 or a misread amount. An explicit 0 from the source is still accepted. CSV rows with a blank price are now skipped instead of imported at $0.
- Sign-in audit rows record the real request duration (an earlier 1.1.1 build recorded a bogus value).
- When an incoming record's barcode belongs to a different item id, the sync logs a distinct `barcode_reassigned` outcome with the displaced item id instead of a plain "updated".
- Shared-barcode conflicts never let older data overwrite newer data: an incoming record must be at least as new as every stored row it would replace, otherwise it is logged as `skipped_stale` and nothing changes. Newer records are logged as `merged` or `barcode_reassigned` with the displaced id. Records with no source last-modified date never displace another item, lose to dated rows when de-duplicating a batch, and are stored without a timestamp so any dated record can replace them. `upsertedCount` no longer counts skipped records; sync and CSV responses include `skippedStaleCount`, shown on the CSV import page.

### Notes
- After upgrading, existing admin sessions end and admins sign in again once. Changing your own password also signs you out.
- Celigo: an item whose price is removed in NetSuite is rejected (`missing: price`) and keeps its last synced price until fixed at the source.
- Known limitation: a password reset made from the command line in the instant between a sign-in's final account check and session issue can leave a success row for a sign-in that was then refused (audit only; no session is issued).
- Known limitation: when two items share a UPC and the newer one later loses that UPC upstream (cleared or inactivated), the other item is logged as `skipped_stale` on every sync and the barcode keeps the old item's data. Re-saving the remaining item in NetSuite (newer Last Modified) resolves it; v1.2's compare report and data-quality page surface these cases.
- Previous release: `v1.1.0`

## 1.1.0 - 2026-11-28

### Added
- Shared admin navigation bar (sticky header, active-page highlighting, mobile menu) with quick links to both scan pages: the kiosk (`/`) and employee lookup (`/lookup`).
- User management page (`/admin/users`): list admins with last sign-in and recent failed sign-ins, add users, reset passwords, and remove users (cannot remove yourself or the last admin; removal is confirmed by typing the username). All changes are audited.
- Admin dashboard with sync health tiles (24h ok/error, error rate, last successful sync, products, new products in 7 days) and daily ok/error charts.
- Activity log filters (level, route, status, date range, free text), server-side pagination, expandable detail with the stored request payload, and CSV export.
- Sync errors view: rejected NetSuite items grouped by internal id with count, first/last seen, latest reason, NetSuite link, and catalog status.
- Structured activity columns: outcome, NetSuite item id, barcode, SKU, reason, duration, request id, client IP, admin actor, and a redacted 8 KB copy of rejected sync payloads.
- Audit rows for admin logins (including failures), logout, kiosk settings changes, logo and CSV uploads, retention changes, and exports.
- Sync and CSV upload responses include `createdCount` / `updatedCount`; products record a first-seen time.
- Activity log retention (default 30 days success, 180 days errors) configurable in Settings or via env, with batched background pruning and a daily rollup table.
- Optional `NETSUITE_ACCOUNT_ID` setting turns NetSuite item ids in the admin views into links.

### Changed
- `/api/sync/products` returns 400 instead of 500 for a JSON `null`/non-object body.
- nginx example forwards `X-Request-ID` for log correlation.

### Fixed
- Single-record syncs with no Display Name fall back to Item Name / SKU instead of being rejected.
- Rejected single-record syncs report which required field (id, UPC, name) was missing instead of a generic "expected payload" error.

### Notes
- First start on an existing database runs a one-time migration (new columns, three indexes, daily rollup backfill). Back up the database first; see docs/admin-observability.md.
- Existing activity rows older than the retention window are pruned gradually after upgrade. Run `VACUUM` manually afterwards to reclaim disk space.
- Celigo/NetSuite tip: the sync only sees what the source saved search returns. Filtering that search to items with a UPC avoids recurring "missing UPC" rejections.
- Previous release: `v1.0.0`

## 1.0.1 - 2026-04-22

### Fixed
- Kiosk screensaver logo no longer shows a stale cached image after an admin re-uploads it.

## 1.0.0 - 2026-04-18

### Added
- Added a global footer version label so every page displays the current app version.

### Changed
- Finalized the initial stable release as version `1.0.0`.
- Improved barcode lookup flow by clearing the input after each scan on both kiosk lookup pages.

### Notes
- This release promotes the app from beta to the first stable `1.0.0` release.
- Previous release: `v0.2.0-beta`

## 0.2.0-beta - 2026-04-07

### Added
- Added admin authentication with NextAuth and SQLite-backed users.
- Added admin product pagination, search, and CSV import entry points.
- Added API activity logging and an admin activity view for sync/import visibility.
- Added wholesale price support across product storage, lookup, admin views, and CSV/Celigo imports.
- Added barcode-scanning UI improvements, including html5-qrcode support and clearer product presentation.
- Added CLI CSV import workflow for NetSuite/Celigo exports.

### Changed
- Improved Celigo payload handling to support wrapper-shaped records and more resilient sync normalization.
- Hardened product upsert behavior to better handle barcode/id drift and conflicting import rows.
- Improved kiosk and product detail UI, including cleaner descriptions and clearer retail/wholesale pricing display.
- Enhanced admin login UX and general product browsing/search flows.
- Updated Next.js compatibility by moving middleware behavior to `proxy.ts`.

### Fixed
- Removed automatic mock/demo data seeding from live product storage.
- Restored native keyboard input behavior on the kiosk page.
- Fixed the user-management CLI entrypoint for CommonJS/top-level await issues.
- Fixed deployment/runtime issues around import/build behavior discovered during VM rollout.

### Notes
- This beta includes the production hardening work needed for CSV imports, Celigo syncs, wholesale price support, and protected admin access.
- Previous release: `v0.1.0-alpha`
