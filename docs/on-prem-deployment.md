# On-prem deployment: Celigo → Price Checker

This guide matches the production layout: **Celigo (cloud)** POSTs to your app’s sync API over **HTTPS**, while **price-checker devices** use an **internal URL** on your LAN. The app process listens on **port 3100**; **nginx** terminates TLS on **443** for internet-facing traffic.

## 1. Celigo: connector and flow

### Pick the application (destination)

- Use **REST API (HTTP)** or **HTTP** under **Universal connectors** in Celigo.
- Do **not** use PostgreSQL, Snowflake, or JDBC for this app—the integration is an HTTP POST to your Next.js server.

### Configure the HTTP destination

| Setting | Value |
|--------|--------|
| Method | `POST` |
| URL | `https://<your-public-hostname>/api/sync/products` |
| Headers | `Content-Type: application/json` |
| Headers | `x-sync-key: <same value as SYNC_API_KEY>` |
| Body | Export JSON. Prefer Celigo’s native `{ "page_of_records": [ ... ] }` or `{ "products": [ ... ] }`—see [README](../README.md) for field mapping. |

### Delta exports

- Set export type to **Delta** and use a **Last Modified** (or equivalent) field so only changed items are sent.

### Reachability (WAN)

- Celigo runs in the **cloud**. It must reach your **public** IP or DNS name, not `localhost`.
- Use **port forwarding** on your firewall (e.g. **WAN TCP 443 → VM internal IP:443**) to nginx, not directly exposing Node on the internet without TLS.

## 2. Application environment

Copy [`.env.example`](../.env.example) to `/opt/pricechecker/shared/.env` on the server (the release layout, see [§10](#10-automatic-updates-and-release-layout); a single-checkout install uses `/opt/pricechecker/.env`):

| Variable | Purpose |
|----------|--------|
| `SYNC_API_KEY` | **Required in production.** Strong secret; sync requests must send `x-sync-key` matching it. If unset, a production server rejects every sync with `503`. |
| `SQLITE_PATH` | Optional override for DB file (default `./data/price-checker.db` under the app directory). The release-layout unit sets it to `/opt/pricechecker/shared/data/price-checker.db`; leave it out of `.env` there. |
| `KIOSK_LOGO_PATH` | Where the uploaded kiosk logo is stored (default `./public/kiosk-screensaver.png` under the app directory). The release-layout unit sets it to `/opt/pricechecker/shared/public/kiosk-screensaver.png` so the logo survives updates. |
| `SYNC_PAUSE_FILE` | Path of the flag file that pauses syncs during a release switch: while it exists and is less than 30 minutes old, `POST /api/sync/products` answers 503 with `Retry-After: 300` and writes nothing. Syncs are also paused, whatever its age, while the updater's switch journal exists (`SYNC_PAUSE_JOURNAL`, default `switch-in-progress` in the same directory). Unset (default): no pause. The release-layout unit sets it to `/opt/pricechecker/shared/state/sync-paused`, and `SYNC_PAUSE_JOURNAL` to `/opt/pricechecker/shared/state/switch-in-progress`. **Set both only with `Environment=` in the unit, never in `.env`**: the updater requires both there explicitly and refuses to update while any `EnvironmentFile=` of the app's unit contains `SYNC_PAUSE_` at all, comments included (see [Syncs during a switch](#syncs-during-a-switch) for moving it). `/api/health` reports the gate's effect, never its paths (`syncGate`: `enabled`, `paused`, and `pathsSha256`, the sha256 of the resolved flag and journal paths), and the updater refuses to switch releases unless it matches. It fails closed: a flag or journal that cannot be checked (any error but "no such file", e.g. permission denied) pauses syncs. See [Syncs during a switch](#syncs-during-a-switch). |
| `AUTO_UPDATE` | `on`, `notify` or `off` (default `off`): nightly self-update, see [§10](#10-automatic-updates-and-release-layout). |

## 3. Proxmox VM (baseline)

- **OS:** Debian 12 or Ubuntu LTS server, minimal.
- **Resources (starting point):** 2 vCPU, 4 GiB RAM, 32+ GiB disk; VirtIO disk and NIC; QEMU Guest Agent enabled.
- **Network:** VM on an internal subnet (e.g. “Servers” VLAN); **RFC1918 only**—no public IP on the VM.
- **IP:** Prefer a UniFi **DHCP reservation** for the VM’s MAC address so the address is stable.

Document: VM hostname, MAC, internal IP (e.g. `10.0.20.50`).

## 4. UniFi (UDM Pro / UniFi Network 10.x)

Names vary slightly by version; search for **Port forwarding** and **Traffic rules** / **Firewall**.

### Internet → sync (Celigo)

1. Confirm your **WAN** address is what DNS points to (or use the static IP in Celigo’s URL).
2. **Port forward:** WAN `443` → price checker VM **internal IP**, port `443` (nginx).
3. Optionally restrict **WAN inbound** to Celigo’s published egress IP ranges if you maintain that list.
4. After enablement, check **Threat Management / IDS** is not blocking legitimate POSTs.

**Hairpin / NAT loopback:** Many sites cannot use the **public** hostname from **inside** the LAN. Kiosks should use the **internal** URL (below), not the public DNS name, unless you have split DNS or hairpin working.

### Internal network → price checkers

1. Place devices on a trusted VLAN (e.g. Store/Staff), not **Guest**, unless you add an explicit allow to **only** this VM.
2. **Allow (LAN):** Source = kiosk VLAN → Destination = **VM IP**, TCP **3100** (direct to Node) or **443** if you also serve the UI via nginx internally.
3. **DNS:** Create a local record (e.g. `pricechecker.internal`) → VM IP so kiosks can open `http://pricechecker.internal:3100/`.
4. If VM and kiosks use **different VLANs**, allow **inter-VLAN** routing and place the allow rule above broad deny rules.
5. Product images may load from **HTTPS** CDNs; allow outbound HTTPS from kiosks or the VM per policy.

## 5. Linux hardening and perimeter (IPv4 only)

This guide assumes **IPv4 only**: the VM uses a private **IPv4** address, DNS for the public hostname is an **A** record, and **WAN port forwarding** targets that IPv4. Do not publish an **AAAA** record unless you intentionally deploy IPv6 end-to-end.

### OS security updates

- On Debian/Ubuntu, enable `unattended-upgrades` so security patches apply without manual `apt upgrade`. 

### SSH

- Use **key-based** login; disable password authentication and direct **root** login over SSH.
- Do **not** port-forward **TCP 22** from the internet. Prefer SSH from a **management VLAN**, **VPN**, or the **Proxmox console** if you lock the firewall tightly.

### UFW from scratch (IPv4 only)

UFW ships on Ubuntu; on Debian install if needed: `sudo apt install ufw`.

1. **Turn off IPv6 in UFW** so it never writes IPv6 rules. Edit `/etc/default/ufw` and set:

   ```text
   IPV6=no
   ```

2. **Default policy:** block unsolicited inbound; allow outbound.

   ```bash
   sudo ufw default deny incoming
   sudo ufw default allow outgoing
   ```

3. **SSH (pick one pattern — avoid locking yourself out; keep Proxmox console handy):**
   - Same-LAN admin, tied to the VM’s NIC (replace `ens18` with your interface from `ip -br a`):

     ```bash
     sudo ufw allow OpenSSH
     ```

     Or restrict to one interface:

     ```bash
     sudo ufw allow in on ens18 to any port 22 proto tcp comment 'SSH'
     ```

   - Stricter: only from an admin or VPN subnet (example `10.0.10.0/24`):

     ```bash
     sudo ufw allow from 10.0.10.0/24 to any port 22 proto tcp comment 'SSH admin net'
     ```

4. **Web (nginx):** allow **443**. Allow **80** as well if you use Let’s Encrypt **HTTP-01** (`/.well-known/acme-challenge/`).

   ```bash
   sudo ufw allow 443/tcp comment 'HTTPS nginx'
   sudo ufw allow 80/tcp comment 'HTTP ACME or redirect'
   ```

5. **Kiosks → Node on 3100 (optional):** only if devices use `http://<VM-IP>:3100/` and you want a host-level allow. Replace the subnet with your kiosk VLAN.

   ```bash
   sudo ufw allow from 10.0.30.0/24 to any port 3100 proto tcp comment 'Kiosk VLAN to Node'
   ```

   If Node listens only on **127.0.0.1** and kiosks use **nginx on 443** internally, skip port **3100** on UFW.

6. **Enable and verify:**

   ```bash
   sudo ufw enable
   sudo ufw status verbose
   sudo ss -tlnp
   ```

   Expect **nginx** listening on IPv4 **443** (and **80** if allowed); expect the app on **127.0.0.1:3100** when bound to localhost.

**WAN exposure:** only your router should present **443** to the internet. Do not add a UFW rule that exposes **3100** to the world; Celigo should hit **HTTPS** on **443** via nginx.

### Service user, data, and backups

- Run the app as a **non-root** user under **systemd** (see [deploy/price-checker.service.example](../deploy/price-checker.service.example)).
- **Backup** the SQLite file on a schedule: see [§9](#9-monitoring-alerts-and-backups) for the nightly backup timer and the restore procedure.
- Releases, shared state and automatic updates: [§10](#10-automatic-updates-and-release-layout).

### Admin UI (`/admin`)

The admin panel requires a username and password (manage accounts at `/admin/users` or with `npm run users`). Sessions expire after 12 hours of inactivity, failed sign-ins are throttled, and removing a user or changing their password ends their sessions. Still restrict access to the LAN/VPN (nginx `allow`, management VLAN), and prefer serving it over HTTPS so credentials don't cross the network in plain text.

## 6. nginx and systemd

- Example reverse proxy: [deploy/nginx-price-checker.conf.example](../deploy/nginx-price-checker.conf.example) (Let’s Encrypt paths—run `certbot` for your public hostname).
- Example service unit: [deploy/price-checker.service.example](../deploy/price-checker.service.example)

The unit runs `npm run start` in `/opt/pricechecker/current` so Node listens on **3100**; nginx proxies `https://…/api/sync/products` to `http://127.0.0.1:3100`.

**Upgrades:** with the release layout, `scripts/auto-update.sh` builds each release next to the running one and switches over; see [§10](#10-automatic-updates-and-release-layout), including [manual deploys](#deploy-or-pin-a-version-by-hand). Never run `npm run build` in `/opt/pricechecker/current` (or in a single checkout) while the app runs, unless `SQLITE_PATH` points at a throwaway file: `next build` loads the database module in parallel workers, so it opens and migrates whatever `SQLITE_PATH` points at, and the first start after an upgrade may run migrations that build indexes over the large `api_activity` table. With the old app still writing, they compete for the write lock. The app waits up to 30 s for a lock (`busy_timeout`); a longer wait fails with `SQLITE_BUSY`.

## 7. Verification checklist

1. **LAN:** `curl -I http://<VM-IP>:3100` — expect HTTP 200 from Next.js.
2. **Kiosk VLAN:** Open `http://<VM-IP>:3100/` in a browser.
3. **WAN (HTTPS):** POST to `https://<public-host>/api/sync/products` with JSON body—expect `401` when the header is missing or wrong (`503` if `SYNC_API_KEY` is not configured); with key, expect `200` and `upsertedCount`.
4. **Celigo:** Run the flow, then open `/admin/products` or scan a barcode on `/`.

## 8. Quick sync test (curl) and health check

```bash
curl -X POST "https://<public-host>/api/sync/products" \
  -H "Content-Type: application/json" \
  -H "x-sync-key: <your-key-if-set>" \
  -d '{"page_of_records":[{"internalId":"1","UPC Code (Variant)":"012345678905","Display Name":"Test","Item Name (Variant)":"SKU1","Sales Description":"Desc","Price (Variant)":1.99}]}'
```

On LAN only (no TLS): use `http://<VM-IP>:3100` instead of `https://<public-host>`.

Health (on the VM itself; this endpoint is not exposed through nginx):

```bash
curl -s http://127.0.0.1:3100/api/health
```

## 9. Monitoring, alerts, and backups

### Health endpoint (LAN only)

`GET /api/health` returns `ok`, `degraded` (stale sync or high sync error rate) or `down` (HTTP 503, database unreadable). It needs no login but contains only aggregate numbers. Details and thresholds: [admin-observability.md](admin-observability.md#health-endpoint).

nginx in the example config exposes **only** `/api/sync/products` to the internet. Keep it that way. If you enable the optional full-site `location /` block, add `location /api/health { deny all; }` to that public server block too, or restrict it to your LAN with `allow`/`deny`.

Thresholds go in `.env` (restart the app after changing them):

| Variable | Default | Meaning |
|----------|---------|---------|
| `HEALTH_SYNC_STALE_MINUTES` | `1440` | Degraded when the last successful (HTTP 200) sync call is older than this. Any 200 counts, even one whose records were all skipped. Keep it above your quietest normal gap (nights, weekends) to avoid a nightly alert pair. |
| `HEALTH_ERROR_RATE_THRESHOLD` | `0.2` | Degraded when more than this share of sync calls in the last hour failed… |
| `HEALTH_ERROR_RATE_MIN_REQUESTS` | `20` | …and at least this many sync calls arrived in that hour. Rejected source records and unauthorized (401) calls are left out of both counts. |
| `HEALTH_UNAUTHORIZED_THRESHOLD` | `100` | Unauthorized sync attempts in the last hour are always listed in `reasons`; the status degrades only above this many. |
| `HEALTH_REJECTED_RATE_THRESHOLD` | `0.5` | Degraded when, in the last hour, at least `HEALTH_ERROR_RATE_MIN_REQUESTS` sync calls were rejected as unusable records and they exceed this share of sync calls. Catches a broken Celigo/NetSuite field mapping without waiting for the freshness limit. |

### Alerts on status changes

`scripts/health-alert.sh` curls the health endpoint and POSTs a short message when the status **changes** (ok → degraded, → down, and back to ok). It does not repeat while the status stays the same. A change to `degraded` or `down` is announced only after `ALERT_CONFIRM_RUNS` consecutive non-ok checks (default 2, so about 10 minutes with the 5-minute timer); a single bad check is not alerted. Recovery to `ok` is announced at once. The last status is kept in `/var/lib/price-checker-health/health-status`, and the count of unconfirmed non-ok checks in `health-status.pending` next to it.

The probe retries up to 3 times, 5 seconds apart, on timeouts, connection refused (the app restarting) and 5xx answers. The body's status is trusted only on HTTP 200, or on 503 when the body says `down` (the app's own "database unreadable" answer). Any other answer, for example a 502 from a proxy or a 5xx with an `ok` body, counts as `down`, and so does no answer at all.

```bash
sudo cp deploy/price-checker-health-alert.service.example /etc/systemd/system/price-checker-health-alert.service
sudo cp deploy/price-checker-health-alert.timer.example   /etc/systemd/system/price-checker-health-alert.timer
sudo systemctl daemon-reload
sudo systemctl enable --now price-checker-health-alert.timer
journalctl -u price-checker-health-alert -n 20      # one line per run
```

Configure in `/opt/pricechecker/shared/.env`:

| Variable | Meaning |
|----------|---------|
| `ALERT_WEBHOOK_URL` | Incoming-webhook URL. When unset, transitions are only logged to the journal. |
| `ALERT_WEBHOOK_FORMAT` | `json` (default) sends `{"text":"…"}`, which works with Slack-compatible webhooks: Slack, Mattermost, Rocket.Chat, Discord (append `/slack` to the Discord webhook URL), and Microsoft Teams incoming webhooks. `text` sends the message as a plain-text body, which is what ntfy-style endpoints expect (`ALERT_WEBHOOK_URL=https://ntfy.example/price-checker`). |
| `ALERT_AUTH_TOKEN` | Optional. Sent as `Authorization: Bearer <token>`, e.g. an ntfy access token (`tk_…`) for a topic that requires login. With `text` format, ntfy alerts also get a title, priority (urgent when down) and tags. |
| `ALERT_NAME` | Label at the start of each message (default `price-checker@<hostname>`). |
| `ALERT_CONFIRM_RUNS` | Consecutive non-ok checks before a degraded/down alert (default `2`; `1` alerts on the first bad check). |
| `HEALTH_URL` | Defaults to `http://127.0.0.1:3100/api/health`. |
| `MAINTENANCE_FLAG` | Default `/run/price-checker/maintenance`. While this file is fresh (under `MAINTENANCE_MAX_AGE_MIN`, default 30, minutes old) the script skips its check entirely: no probe, no alert, state unchanged. `scripts/auto-update.sh` and the layout migration write it while they stop the app on purpose; an older flag is ignored, so a crashed updater cannot silence alerts for long. |

The sending code is in `scripts/lib/notify.sh`, shared with `scripts/auto-update.sh`. The webhook URL and the token are handed to curl as a config on stdin, so neither shows up in the process list (`ps`). Backslashes and double quotes in them are escaped. A value containing a newline or carriage return is refused: the script logs an error and exits 1 without sending.

If the webhook POST fails, the script exits 1 (the unit shows failed) and keeps the old status, so the alert is retried 5 minutes later. If the app doesn't answer at all, that counts as `down`.

Test it once: `sudo systemctl start price-checker-health-alert && journalctl -u price-checker-health-alert -n 5`. To force a test message, write a different status into the state file first (`echo degraded | sudo tee /var/lib/price-checker-health/health-status`); the recovery message is sent on the next run.

### Nightly backups

`scripts/backup-db.sh` makes an online copy with `sqlite3 <db> "VACUUM INTO '…'"` (safe while the app is running: it reads one consistent snapshot, writers carry on, and the copy never restarts because of them; the copy is also compacted), checks the copy with `PRAGMA quick_check`, gzips it to `price-checker-YYYYmmdd-HHMMSS.db.gz`, copies the kiosk logo (`KIOSK_LOGO_PATH`) next to it if present (a failed logo copy only logs a warning, and retention and rsync still run), and keeps the newest `BACKUP_KEEP` of each. With `BACKUP_REMOTE` set it also rsyncs the newest files off the VM. Any failure exits non-zero, so the timer unit shows **failed** (check with `systemctl list-timers` / `systemctl --failed`, or alert on it). The example unit runs it under `flock` on `/opt/pricechecker/shared/deploy.lock`, the lock `scripts/auto-update.sh` holds, so a backup waits for a running update (up to 45 minutes) instead of overlapping it.

```bash
sudo apt install sqlite3 rsync
sudo cp deploy/price-checker-backup.service.example /etc/systemd/system/price-checker-backup.service
sudo cp deploy/price-checker-backup.timer.example   /etc/systemd/system/price-checker-backup.timer
sudo systemctl daemon-reload
sudo systemctl enable --now price-checker-backup.timer
sudo systemctl start price-checker-backup            # run once now
journalctl -u price-checker-backup -n 20
ls -lh /var/lib/price-checker-backups/
```

| Variable | Default | Meaning |
|----------|---------|---------|
| `BACKUP_DIR` | `/var/lib/price-checker-backups` (from the unit; `<app>/backups` when run by hand) | Where backups go. |
| `BACKUP_KEEP` | `14` | Backups to keep locally. |
| `BACKUP_REMOTE` | unset | rsync destination such as `backup@nas:/srv/backups/price-checker`. Uses ssh in batch mode: create a key for the service user (`sudo install -d -o pricechecker -g pricechecker -m 700 /opt/pricechecker/.ssh` if it does not exist, then `sudo -u pricechecker ssh-keygen -t ed25519`, file under `/opt/pricechecker/.ssh/`), authorize it on the target, and connect once by hand (`sudo -u pricechecker ssh backup@nas true`) to accept the host key. Old files on the remote are not pruned; rotate them there. |
| `SQLITE_PATH` | `<app>/data/price-checker.db` (the example unit sets `/opt/pricechecker/shared/data/price-checker.db`) | Same variable the app uses. |
| `KIOSK_LOGO_PATH` | `<app>/public/kiosk-screensaver.png` (the example unit sets `/opt/pricechecker/shared/public/kiosk-screensaver.png`) | Same variable the app uses. |

Disk: a copy needs about the size of the database (≈550 MB) of free space while it is compressed. A gzipped copy is usually much smaller, and 14 are kept. A backup of a database that size takes tens of seconds and runs at idle I/O priority. The example unit stops a backup that has not finished 75 minutes after it started, including up to 45 minutes waiting for a running update (`TimeoutStartSec=75min`, e.g. a stalled rsync), and the unit then shows failed.

### Restore

Run the whole procedure in one root shell, so the variables carry from step to step. The backup holds the admin password hashes, so every copy stays private (`umask 077`, a `mktemp -d` work directory, never a fixed `/tmp` path). The paths are for the release layout ([§10](#10-automatic-updates-and-release-layout)); on a single checkout use `DATA=/opt/pricechecker/data` and skip the lock.

```bash
sudo -i
umask 077
BACKUP=/var/lib/price-checker-backups/price-checker-YYYYmmdd-HHMMSS.db.gz   # the one to restore
DATA=/opt/pricechecker/shared/data
# Hold the deploy lock for as long as this shell is open, so no automatic update starts mid-restore.
exec 9>>/opt/pricechecker/shared/deploy.lock && flock -w 600 9 && echo "OK: lock held"
```

1. Stop the app so nothing writes during the swap. Celigo retries failed calls; anything synced after the backup time must be re-sent (step 5).

   ```bash
   systemctl stop price-checker
   systemctl is-active price-checker      # must print: inactive
   ```

2. Decompress into a private work directory and check the copy:

   ```bash
   WORK="$(mktemp -d -p /var/tmp)"        # mode 700, unique name; /var/tmp is on disk (/tmp may be RAM)
   gunzip -c "$BACKUP" > "$WORK/restore.db"
   sqlite3 "$WORK/restore.db" "PRAGMA integrity_check;"     # must print: ok
   ```

3. Move the live database **and its `-wal` / `-shm` files** into a new rollback directory. Never leave an old `-wal` next to a restored file: SQLite would replay it into the restored database and corrupt it. Files that don't exist are skipped; if moving one that does exist fails, stop here.

   ```bash
   ROLLBACK="$(mktemp -d "$DATA/pre-restore-$(date +%Y%m%d-%H%M%S)-XXXXXX")" &&
   ( for f in price-checker.db price-checker.db-wal price-checker.db-shm; do
       if [ -e "$DATA/$f" ] || [ -L "$DATA/$f" ]; then mv -- "$DATA/$f" "$ROLLBACK/" || exit 1; fi
     done ) &&
   echo "OK: live files moved to $ROLLBACK" ||
   echo "ABORT: a move failed. Do not continue; see 'Undo an aborted step 3' below."
   ls -la "$ROLLBACK"; ls -la "$DATA"     # $DATA must have no price-checker.db* left
   ```

4. Copy the restored file in, give it to the service user, and start the app:

   ```bash
   ( for n in price-checker.db price-checker.db-wal price-checker.db-shm; do   # subshell: STOP must not close your root shell
       if { [ -e "$DATA/$n" ] || [ -L "$DATA/$n" ]; }; then echo "STOP: $DATA/$n is still there; finish step 3 first"; exit 1; fi
     done ) &&
   cp -- "$WORK/restore.db" "$DATA/price-checker.db" &&
   chown pricechecker:pricechecker "$DATA/price-checker.db" &&
   chmod 600 "$DATA/price-checker.db" &&
   systemctl start price-checker &&
   { # health: HTTP 200 and status ok or degraded (curl -f fails on 503 "down")
     S=; H="$(curl -fsS --retry 5 --retry-connrefused --retry-delay 2 http://127.0.0.1:3100/api/health)" &&
     S="$( { command -v jq >/dev/null && printf '%s' "$H" | jq -r '.status // empty'; } 2>/dev/null ||
           printf '%s' "$H" | sed -n 's/^[^"]*"status"[[:space:]]*:[[:space:]]*"\([a-z]*\)".*/\1/p' | head -n 1 )" &&
     case "$S" in ok|degraded) true ;; *) false ;; esac ||
     { echo "HEALTH CHECK FAILED (status: ${S:-none}). Need HTTP 200 with status ok or degraded."; echo "  Look at: systemctl status price-checker; journalctl -u price-checker -n 50 --no-pager; curl -sS http://127.0.0.1:3100/api/health"; false; } &&
     echo "OK: app is up; health status: $S"; }
   ```

   The last line must start with `OK:`. `degraded` is accepted: the last sync in the restored data may be old enough to trip the freshness check until you catch up in step 5. `HEALTH CHECK FAILED` means the app did not answer, answered with an error (HTTP 503 is `down`: the database could not be read), or reported another status; check the service log before going on.

   Optionally restore the kiosk logo from the same night (only after the step above printed `OK:`):

   ```bash
   install -o pricechecker -g pricechecker -m 644 /var/lib/price-checker-backups/kiosk-screensaver-YYYYmmdd-HHMMSS.png /opt/pricechecker/shared/public/kiosk-screensaver.png
   ```

   The app switches the restored file back to WAL mode on open and runs any pending migrations.

5. Catch up on changes since the backup: re-run the Celigo flow for the gap (or a full export), or import a full NetSuite CSV on `/admin/upload` (9 MB upload limit; a full catalog export of about 41k items measured about 5.4 MB). Then run the NetSuite compare on `/admin/data-quality/compare` to confirm nothing is missing. Once you're satisfied, remove the work copy and the rollback directory: `rm -rf -- "$WORK" "$ROLLBACK"`, and close the root shell (`exit`) to release the deploy lock.

#### Undo an aborted step 3

If step 3 printed ABORT, some live files moved and at least one did not. The files still in `$DATA` are part of the live database (a `-wal` there can hold committed data). **Do not delete anything.** The block below moves back only what moved, never overwrites, and starts the app only if every original file is back; otherwise it stops and leaves the app stopped for you to resolve by hand. After starting the app it checks health and prints `OK:` only for HTTP 200 with status `ok` or `degraded`; otherwise it prints `STOP: health check failed` and exits non-zero, leaving the app running for you to inspect.

```bash
DATA=/opt/pricechecker/shared/data
# Same shell as step 3: $ROLLBACK is already set and is kept. New shell: set it from
#   ls -d /opt/pricechecker/shared/data/pre-restore-*
ROLLBACK="${ROLLBACK:-/opt/pricechecker/shared/data/pre-restore-...}"
(
  set -euo pipefail
  : "${DATA:?}" "${ROLLBACK:?}"
  [ -d "$ROLLBACK" ] || { echo "STOP: $ROLLBACK is not a directory; set ROLLBACK first"; exit 1; }
  systemctl is-active --quiet price-checker && { echo "STOP: the app is running"; exit 1; }
  shopt -s nullglob
  # Only the three SQLite files; other price-checker.db.* files (old .bak copies) are left alone.
  for name in price-checker.db price-checker.db-wal price-checker.db-shm; do
    f="$ROLLBACK/$name"
    { [ -e "$f" ] || [ -L "$f" ]; } || continue
    if { [ -e "$DATA/$name" ] || [ -L "$DATA/$name" ]; }; then echo "STOP: $name exists in both places; resolve by hand"; exit 1; fi
    mv -n -- "$f" "$DATA/"
    { [ -e "$DATA/$name" ] || [ -L "$DATA/$name" ]; } && { [ ! -e "$f" ] && [ ! -L "$f" ]; } || { echo "STOP: moving $name failed"; exit 1; }
  done
  [ -e "$DATA/price-checker.db" ] || { echo "STOP: no price-checker.db in $DATA"; exit 1; }
  for name in price-checker.db price-checker.db-wal price-checker.db-shm; do
    if { [ -e "$ROLLBACK/$name" ] || [ -L "$ROLLBACK/$name" ]; }; then echo "STOP: $name still in $ROLLBACK"; exit 1; fi
  done
  ls -la "$DATA"
  systemctl start price-checker
  # Health: HTTP 200 and status ok or degraded (curl -f fails on 503 "down").
  S=; H="$(curl -fsS --retry 5 --retry-connrefused --retry-delay 2 http://127.0.0.1:3100/api/health)" &&
  S="$( { command -v jq >/dev/null && printf '%s' "$H" | jq -r '.status // empty'; } 2>/dev/null ||
        printf '%s' "$H" | sed -n 's/^[^"]*"status"[[:space:]]*:[[:space:]]*"\([a-z]*\)".*/\1/p' | head -n 1 )" &&
  case "$S" in ok|degraded) true ;; *) false ;; esac ||
    { echo "STOP: health check failed (status: ${S:-none}); the app is running but not healthy."; echo "  Look at: systemctl status price-checker; journalctl -u price-checker -n 50 --no-pager; curl -sS http://127.0.0.1:3100/api/health"; exit 1; }
  echo "OK: original files back in place; app started; health status: $S"
)
```

#### Roll back after a completed restore

Use this only after step 4 installed the restored file, to return to the database as it was before the restore. In a new shell, find the rollback directory with `ls -d /opt/pricechecker/shared/data/pre-restore-*`. The block sets the restored files aside (never deletes them), moves every original back, and starts the app only if all of that succeeded. On any failure it stops with the app stopped, so SQLite never opens a database beside the wrong `-wal`. After the start it checks health the same way as restore step 4 and prints `OK:` only for HTTP 200 with status `ok` or `degraded`; otherwise `STOP: health check failed`, with the app left running for you to inspect.

```bash
DATA=/opt/pricechecker/shared/data
# Kept if already set in this shell; otherwise set it from: ls -d /opt/pricechecker/shared/data/pre-restore-*
ROLLBACK="${ROLLBACK:-/opt/pricechecker/shared/data/pre-restore-...}"
(
  set -euo pipefail
  : "${DATA:?}" "${ROLLBACK:?}"
  [ -d "$ROLLBACK" ] || { echo "STOP: $ROLLBACK is not a directory; set ROLLBACK first"; exit 1; }
  # Check before stopping anything, so a wrong directory or a re-run leaves the app up.
  [ -e "$ROLLBACK/price-checker.db" ] || { echo "STOP: no pre-restore database in $ROLLBACK"; exit 1; }
  systemctl stop price-checker
  systemctl is-active --quiet price-checker && { echo "STOP: the app did not stop"; exit 1; }
  shopt -s nullglob
  # 1. Set the restored file and its own -wal/-shm aside; $DATA must end up empty of them.
  # Only the three SQLite files; other price-checker.db.* files (old .bak copies) are left alone.
  files=(price-checker.db price-checker.db-wal price-checker.db-shm)
  mkdir -p "$ROLLBACK/restored"
  for name in "${files[@]}"; do
    if { [ -e "$DATA/$name" ] || [ -L "$DATA/$name" ]; }; then mv -- "$DATA/$name" "$ROLLBACK/restored/"; fi
  done
  for name in "${files[@]}"; do
    if { [ -e "$DATA/$name" ] || [ -L "$DATA/$name" ]; }; then echo "STOP: could not clear $DATA/$name"; exit 1; fi
  done
  # 2. Move every original back and check each one arrived.
  for name in "${files[@]}"; do
    f="$ROLLBACK/$name"
    { [ -e "$f" ] || [ -L "$f" ]; } || continue
    mv -n -- "$f" "$DATA/"
    { [ -e "$DATA/$name" ] || [ -L "$DATA/$name" ]; } && { [ ! -e "$f" ] && [ ! -L "$f" ]; } || { echo "STOP: moving $name back failed"; exit 1; }
  done
  for name in "${files[@]}"; do
    if { [ -e "$DATA/$name" ] || [ -L "$DATA/$name" ]; }; then chown -h pricechecker:pricechecker "$DATA/$name"; fi
  done
  ls -la "$DATA"
  systemctl start price-checker
  # Health: HTTP 200 and status ok or degraded (curl -f fails on 503 "down").
  S=; H="$(curl -fsS --retry 5 --retry-connrefused --retry-delay 2 http://127.0.0.1:3100/api/health)" &&
  S="$( { command -v jq >/dev/null && printf '%s' "$H" | jq -r '.status // empty'; } 2>/dev/null ||
        printf '%s' "$H" | sed -n 's/^[^"]*"status"[[:space:]]*:[[:space:]]*"\([a-z]*\)".*/\1/p' | head -n 1 )" &&
  case "$S" in ok|degraded) true ;; *) false ;; esac ||
    { echo "STOP: health check failed (status: ${S:-none}); the app is running but not healthy."; echo "  Look at: systemctl status price-checker; journalctl -u price-checker -n 50 --no-pager; curl -sS http://127.0.0.1:3100/api/health"; exit 1; }
  echo "OK: rolled back; app started; health status: $S"
)
```

## 10. Automatic updates and release layout

From 1.3.0 the VM keeps every release in its own directory and can update itself every night. `scripts/auto-update.sh` builds the newest release tag next to the running one, switches over at 03:30 (the app is down for about a minute, syncs are paused for a few), checks health, and switches back, database included, if the new release is not healthy. Every step of a switch is journalled, so a run killed half way (power loss, OOM) is finished or undone by the next run.

> **Security model.** Whoever can push a `vX.Y.Z` tag that ends up on `main` runs code as root on every VM with `AUTO_UPDATE=on` (the updater builds and starts what the tag points at). Before turning automatic updates on, protect the GitHub repository: a **tag ruleset** that lets only the maintainers create, update or delete `v*` tags, and **branch protection** on `main` (pull requests with review, no force pushes, no deletion). The VMs must also check tag signatures ([Tag signatures](#tag-signatures)): with `AUTO_UPDATE=on` the updater and the migration refuse to run without them, unless `/etc/price-checker/auto-update.conf` says `AUTO_UPDATE_ALLOW_UNSIGNED=1`.

### Layout

```text
/opt/pricechecker/                    root:root 755 (also the pricechecker user's home)
  current -> releases/v1.3.0          the release the service runs
  previous -> releases/v1.2.1         the release before it (the rollback target)
  releases/                           root:root 755
    <tag>/                            source + node_modules + build: root:pricechecker,
                                      read-only for the app (750/640), closed to others;
                                      only .next/cache (image optimizer) is owned by pricechecker
  shared/                             root:pricechecker 750: state that survives updates
    .env                              settings, root:pricechecker 640
    data/price-checker.db             SQLite database (+ -wal/-shm), pricechecker 700
    data/failed-update-<stamp>-<tag>/ database of a rolled-back update (newest 2 kept)
    public/kiosk-screensaver.png      uploaded kiosk logo (KIOSK_LOGO_PATH), pricechecker
    pre-update/                       database copies taken just before each update (newest 3), pricechecker 700
    state/switch-in-progress          journal of a release switch in progress (root); syncs get 503 while it exists
    state/sync-paused                 present while a switch is in progress: syncs get 503
    deploy.lock                       flock: updates, backups and manual deploys never overlap
  repo.git/                           root-only (700) mirror of GitHub (main + tags) the releases come from
  bin/                                root-owned copies of auto-update.sh, health-alert.sh,
                                      backup-db.sh and lib/notify.sh, refreshed by each update
  .ssh/                               pricechecker's ssh keys (BACKUP_REMOTE)
/etc/price-checker/auto-update.conf   root-owned: repository URL, tag signature checks
/var/lib/price-checker-update/        updater state (root): failed-tags, logs/run-*.log
/run/price-checker/maintenance        exists only while an update or migration has the app stopped
```

**Users.** The updater runs as root and executes only root-owned code (`bin/`, the `repo.git` mirror). Builds run as a separate system user, **`pricechecker-build`** (no login shell, no home directory, not in the `pricechecker` group), so a build cannot read `shared/` (`.env`, the database, the pre-update copies) or any other release, and cannot change them. The build gets the tag's tree through `git archive` (no `.git` in a release), its own npm cache and a throwaway database, all deleted afterwards. The build user is listed in `/etc/cron.deny` and `/etc/at.deny`, and its crontab and `at` jobs are removed after every build, so nothing it leaves behind runs later. The finished release has every extended ACL removed (`setfacl -b -k`, not following links), is refused if any file in it has a second hard link (one could be a link to a root-owned file elsewhere), and is then made `root:pricechecker` and read-only; the app (`pricechecker`) can write only `.next/cache` inside it. (With a read-only `.next/cache`, Next.js still serves images but logs `EACCES` and re-optimizes every request.) Database work during a switch (copies, restore) runs as `pricechecker`.

Each release has `public/kiosk-screensaver.png` linked to `shared/public/` so releases before 1.3.0, which write the logo there, keep working; 1.3.0 reads and writes `KIOSK_LOGO_PATH` and serves the logo at `/api/kiosk-logo`.

### Rollout: migration, attended first update, then automatic

Turn this on in three steps, each attended, on a quiet evening. Celigo keeps running; its calls during the short windows below fail and are retried (see [Syncs during a switch](#syncs-during-a-switch)).

**Before you start**

- GitHub: tag ruleset and `main` branch protection as in the security note above.
- Tag signatures (**required** before `AUTO_UPDATE=on`): sign release tags and put the maintainers' keys on the VM, steps 1 and 2 of [Tag signatures](#tag-signatures). The migration keeps an existing `/etc/price-checker/auto-update.conf` and otherwise writes one with the signers line commented out; turn it on (step 3 there) before step 2 below.
- The backup unit must write outside `/opt/pricechecker`: `Environment=BACKUP_DIR=/var/lib/price-checker-backups` as in [deploy/price-checker-backup.service.example](../deploy/price-checker-backup.service.example) (or `BACKUP_DIR` in `.env`). The migration refuses when `BACKUP_DIR` is unset or inside the app directory, because the old checkout is renamed aside and the backups would go with it. Move existing backups there first.
- Hardening prerequisites, checked by the migration and by every update: the `acl` package (`setfacl`; `sudo apt-get install acl`) and `fs.protected_hardlinks = 1` (`sysctl fs.protected_hardlinks`; the default on Ubuntu and Debian). If `at` is installed, `atq` must work as root: the build user's `at` jobs count as removed only when a listing before and after the removal succeeded, so a failing `atq` refuses the update (and the migration). `/etc/cron.deny` and `/etc/at.deny` are created if missing (existing lines kept) to list the build user. If `/etc/cron.allow` or `/etc/at.allow` exists it decides instead of the deny file: the migration and the updater refuse when it lists the build user (remove it from there).
- Custom app unit: if you keep your own `price-checker.service` instead of the migration's drop-in, copy the `ExecCondition=` line of [deploy/price-checker.service.example](../deploy/price-checker.service.example) into it unchanged except for the paths, on one physical line (no backslash continuation) and as the unit's only `ExecCondition=` (drop-ins included; it runs as root, `+`, and carries the version mark `g=price-checker-start-gate-v2`), then `systemctl daemon-reload`; keep `price-checker-update-resume.service` enabled for boot (`systemctl enable`, which creates its `multi-user.target.wants` link: `static`, `linked` or a `--runtime` enable do not count). The updater refuses to switch releases unless the resume unit is enabled that way and the app unit has the current gate: run as root, with the version mark, the journal, the start permit, the updater's path (`/opt/pricechecker/bin/auto-update.sh`) and the hold check. A gate from an earlier 1.3.0 build (including the multi-line one) must be replaced.
- Run the updater only by its full path, `sudo /opt/pricechecker/bin/auto-update.sh` (the timer and the resume unit do): the start gate recognises the updater's run by that exact argument, and any other invocation (a relative path, a copy, `bash auto-update.sh`) is refused, except `--dry-run`.
- Free disk: the migration needs room for a second `node_modules` and build (about 1 GB) and a copy of the database.

**Step 1: migrate (attended).** `scripts/migrate-to-release-layout.sh` converts the existing install (`/opt/pricechecker` as a git checkout on a release tag). It refuses to start if anything is unexpected (not on a tag, local changes to tracked files, the unit runs from somewhere else, `.env` sets `SQLITE_PATH` or `KIOSK_LOGO_PATH`, `BACKUP_DIR` unset or inside the app directory, too little disk, the app unhealthy, a backup running). It creates the build user and `/etc/price-checker/auto-update.conf` (repository URL: the public GitHub `https` URL unless you set another one there first), builds the first release from the commit the checkout is on, as the build user, while the app keeps running, then:

1. pauses the backup and health-alert timers and syncs (`shared/state/sync-paused`), stops the app,
2. **copies** the database (`-wal`/`-shm` included), `.env`, the logo and `.ssh` into the new layout,
3. renames the old checkout to `/opt/pricechecker.pre-release-<stamp>` (never deleted),
4. adds systemd drop-ins (`/etc/systemd/system/<unit>.service.d/10-release-layout.conf`) that point `price-checker`, `price-checker-backup` and `price-checker-health-alert` at the new paths (the app's drop-in also sets `SYNC_PAUSE_FILE`, `SYNC_PAUSE_JOURNAL` and the `ExecCondition=` described under [At boot](#crash-safety), copied from `deploy/price-checker.service.example`), and installs `price-checker-auto-update.service` and `price-checker-update-resume.service` from `deploy/` (unless they exist) and enables the resume unit, also one that already existed (see [Crash safety](#crash-safety)),
5. starts the app and checks health (a healthy answer, then 3 in a row 20 s apart),
6. restores the timers and un-pauses syncs.

Before any of this, the build is checked the way the updater checks it (no build-user process, crontab or `at` job left, extended ACLs removed, no file hard-linked to a name outside the release, no symlink where root writes, the tree root-owned without following links, then flushed to disk), and the app user must be able to read the release through `current`. The copied database is flushed to disk before the app opens it. With `AUTO_UPDATE=on` in `.env` it refuses unless tag signatures are set up (or `AUTO_UPDATE_ALLOW_UNSIGNED=1`).

Any failure from step 1 on (an error, a failed health check, Ctrl-C, SIGTERM, a lost SSH session) runs one undo that looks at what is on disk, whatever step was reached: its drop-ins and units removed (the resume unit disabled), paths renamed back, the old checkout started, timers restored. It reports success only when the old checkout is back at `/opt/pricechecker`, the unit runs it and it answers healthy; otherwise it says URGENT and exits 2. The app is down for the database copy plus one start (well under a minute for a database of about 550 MB); syncs are paused about a minute longer, until the health checks pass. Running the script again on a converted install only re-checks it.

```bash
# Get the release that ships the scripts, outside /opt/pricechecker.
sudo git clone --depth 1 --branch v1.3.0 https://github.com/<owner>/<repo>.git /root/price-checker-v1.3.0
# Optional: another repository URL (a fork or mirror; must be readable by root without a key).
#   sudo install -d -m 755 /etc/price-checker
#   echo 'AUTO_UPDATE_REPO_URL=https://github.com/<owner>/<repo>.git' | sudo tee /etc/price-checker/auto-update.conf
#   sudo chmod 600 /etc/price-checker/auto-update.conf
# Check (changes nothing). Fix whatever it refuses, then run it for real.
sudo /root/price-checker-v1.3.0/scripts/migrate-to-release-layout.sh --dry-run
sudo /root/price-checker-v1.3.0/scripts/migrate-to-release-layout.sh
```

The release the migration creates is the tag the checkout was on (for example v1.2.1). Releases before 1.3.0 do not have the sync pause, so if the checkout is on v1.2.x, Celigo calls during the migration's health checks are accepted; if the migration then undoes itself, those writes stay in the database of the moved-aside layout (`/opt/pricechecker.failed-release-layout-<stamp>`). Re-run the Celigo flow afterwards in that case. The old (v1.2.x) health-alert script does not know the maintenance flag: a check that was already running when the migration stopped the app can count the app as down, and with `ALERT_CONFIRM_RUNS=1` send one DOWN alert followed by RECOVERED. Ignore that pair.

The migration prints an undo recipe at the end; in short (as root):

```bash
systemctl disable --now price-checker-auto-update.timer
systemctl disable price-checker-update-resume
systemctl stop price-checker
rm -f /etc/systemd/system/price-checker{,-backup,-health-alert}.service.d/10-release-layout.conf
rm -f /etc/systemd/system/price-checker-{auto-update,update-resume}.service
systemctl daemon-reload
mv /opt/pricechecker /opt/pricechecker.release-layout-$(date +%Y%m%d-%H%M%S)
mv /opt/pricechecker.pre-release-<stamp> /opt/pricechecker
systemctl start price-checker
```

The old checkout holds the database as it was at the migration. To keep changes made since, move its `data/price-checker.db*` aside and copy `shared/data/price-checker.db*` from the renamed layout over before starting.

**Step 2: first update (attended).** Tag signatures must be on in `/etc/price-checker/auto-update.conf` ([Tag signatures](#tag-signatures), step 3). The migration installed the two services; install the timer but leave it off, and run the first update by hand while you watch it:

```bash
sudo cp /root/price-checker-v1.3.0/deploy/price-checker-auto-update.timer.example /etc/systemd/system/price-checker-auto-update.timer
sudo systemctl daemon-reload
systemctl is-enabled price-checker-update-resume                   # enabled
ls /etc/systemd/system/multi-user.target.wants/price-checker-update-resume.service   # enabled for boot
busctl --json=short get-property org.freedesktop.systemd1 /org/freedesktop/systemd1/unit/price_2dchecker_2eservice org.freedesktop.systemd1.Service ExecConditionEx | jq -c '.data | map([.[0], (.[1] | length), .[2]])'   # [["/bin/sh",3,["privileged"]]]: one gate, three arguments, run as root (the updater compares the script byte for byte with the example's)
sudo AUTO_UPDATE=on /opt/pricechecker/bin/auto-update.sh --dry-run   # what it would do
sudo AUTO_UPDATE=on /opt/pricechecker/bin/auto-update.sh             # the update itself
readlink /opt/pricechecker/current; curl -s http://127.0.0.1:3100/api/health
```

Check the kiosks, the admin pages and the next Celigo run.

**Step 3: turn on automatic updates.**

```bash
echo 'AUTO_UPDATE=on' | sudo tee -a /opt/pricechecker/shared/.env
sudo systemctl enable --now price-checker-auto-update.timer
systemctl list-timers price-checker-auto-update.timer
```

Once you are happy (a few days), remove the old checkout and the clone: `sudo rm -rf /opt/pricechecker.pre-release-<stamp> /root/price-checker-v1.3.0`.

**Fresh install** (no existing checkout): install the single-checkout way first (clone a release tag to `/opt/pricechecker`, `npm ci && npm run build`, `.env`, and a unit with `WorkingDirectory=/opt/pricechecker` and `ExecStart=/usr/bin/npm run start --prefix /opt/pricechecker`), then follow the three steps above, and install the backup and health-alert units from `deploy/` afterwards (the examples use the release layout). `deploy/price-checker.service.example` shows the app unit the migration ends up with: it leaves your unit in place and adds a drop-in with the same settings.

### How an automatic update works

`price-checker-auto-update.timer` starts `/opt/pricechecker/bin/auto-update.sh` at 03:30 plus up to 10 minutes, an hour after the backup (02:30 plus up to 15). A missed run (VM off) is not made up at boot. The backup and the updater take the same lock (`shared/deploy.lock`), so whichever starts second waits; the updater reads which release is current only once it holds the lock.

1. Read `AUTO_UPDATE` from `shared/.env` (`off` when unset: nothing happens, unless an interrupted switch is pending). Take the lock.
2. **Interrupted switch?** If `shared/state/switch-in-progress` exists, finish it first (see [Crash safety](#crash-safety)), then stop.
3. With `AUTO_UPDATE=on`, refuse (and alert once) unless tag signatures are checked or `AUTO_UPDATE_ALLOW_UNSIGNED=1`. Fetch `main` and the tags from `AUTO_UPDATE_REPO_URL` into `repo.git` (5-minute timeout). Pick the highest **stable** tag `vX.Y.Z` above the running release (pre-release tags such as `v1.4.0-rc.1` are ignored), at most `AUTO_UPDATE_PIN`, skipping tags that were rolled back before, tags not on `main`, unsigned tags (when signatures are checked; the signature must be on an annotated tag object whose own `tag` name is that tag and which points at a commit, so a signed `v1.4.0-rc.1` re-pointed by a `v1.4.0` ref does not count) and tags whose `package.json` has another version (from v1.3.0); skipped tags are logged once per run and a lower valid tag is still chosen. Never a downgrade. Nothing newer: log "up to date" and stop.
4. `AUTO_UPDATE=notify`: send "vX.Y.Z available" once per tag, and stop.
5. Preflight: required tools and the build user; leftovers of an interrupted build (`releases/*.tmp`, `releases/.build-*`) removed; free disk on each filesystem involved for the release build plus 2 × (database + WAL) (the pre-update copy and the staging copy for a possible rollback, each counted on its own filesystem); a healthy app; the **sync gate**: the running app's `/api/health` must report `syncGate` enabled with the `pathsSha256` of `shared/state/sync-paused` and `shared/state/switch-in-progress` (a release before 1.3.0 reports none), and in every case the unit's environment for its next start must set `SYNC_PAUSE_FILE` and `SYNC_PAUSE_JOURNAL`, both explicitly, to those paths, from the unit's own `Environment=` only (as loaded, read over D-Bus as a string array: other entries, with blanks, quotes or `;`, do not matter; an entry for either key with an escaped character is refused); an `EnvironmentFile=` that contains `SYNC_PAUSE_` anywhere (comments included; the file is read whole, not parsed), a required one (no leading `-`) that cannot be read, one with glob characters (`*`, `?`, `[`), an `UnsetEnvironment=` or `PassEnvironment=` naming either key, `SYNC_PAUSE_` in the service manager's environment (`systemctl show-environment`), a `.env`, `.env.production`, `.env.local` or `.env.production.local` in the release about to start that contains `SYNC_PAUSE_`, and an empty value ("set but empty") are refused; every systemd read behind these checks (and the start gate's) fails closed: a failed or unparseable read refuses (see [Syncs during a switch](#syncs-during-a-switch)); the **units**: `price-checker-update-resume.service` enabled for boot (`is-enabled` says `enabled` and its `multi-user.target.wants` link exists) and the app unit's start gate: no `systemctl daemon-reload` pending (`NeedDaemonReload=no`; otherwise refused: run `systemctl daemon-reload`), the `*.conf` drop-ins on disk in every unit directory (`/etc`, `/run`, `/usr/lib` and the others of `systemd-analyze unit-paths`; `<unit>.service.d/`, the dash-prefix `price-.service.d/` and `service.d/`) exactly the loaded `DropInPaths` (systemd does not notice a drop-in in a directory created since the last reload; refused: run `systemctl daemon-reload`), and in its unit files (`FragmentPath`, then each of `DropInPaths`, read directly in that order as systemd parses them: comments skipped, an empty `ExecCondition=` resetting the list, only `[Service]` counting, no carriage return or NUL byte) exactly one `ExecCondition=` in effect, alone on one physical line (one built from a backslash-continued line is refused, even when it joins to the gate) and byte for byte the example's one-line gate with this install's paths, and loaded by systemd with exactly that argv, read over D-Bus as structured data (`busctl get-property org.freedesktop.systemd1 <unit path> org.freedesktop.systemd1.Service ExecConditionEx`, the unit path from `LoadUnit`; parsed with `jq` when installed, else busctl's plain output must be exactly the one line of that entry): one entry, `/bin/sh` as root (flags exactly `privileged`), argv exactly `/bin/sh`, `-c` and the gate script byte for byte; a busctl or parse failure is refused. This is the authoritative check, since `NeedDaemonReload` compares file mtimes (a drop-in restored with `cp -a` keeps its old mtime, so a stale gate can stay loaded with `NeedDaemonReload=no`) and `systemctl show` joins argv with blanks (a script split into several arguments looks the same there). So a gate watching a lookalike path such as `switch-in-progress.bak`, a script split into several arguments, any changed blank, or a second gate in a drop-in is refused (see [At boot, and the start permit](#crash-safety)); the **scheduler**: cron and `at` must refuse the build user (an allow file that lists it, or no allow file and a deny file that does not, is refused), and its crontab (the spool file itself, since `crontab -u` refuses a denied user) and `at` jobs are removed and confirmed gone (`atq` must list successfully before and after the removal). Otherwise notify "not started" and stop. After the build, right before the switch journal is written and the app stopped, the start gate and the sync gate (with the built release's `.env` files) are checked again: a failure there also stops with "not started", the old release still serving.
6. Build `releases/<tag>.tmp` as `pricechecker-build`: `git archive` of the tag's commit, `npm ci && npm run build` with a clean environment, a per-build npm cache and `SQLITE_PATH` on a throwaway database (the build opens and migrates whatever it points at), killed with its whole process group after `BUILD_TIMEOUT` (45 minutes). Before root touches the result, no process of the build user may still be running (one left 5 s after the build fails it), its crontab and `at` jobs are removed and must be gone (otherwise the build fails), extended ACLs are stripped, a file with a hard link to a name **outside** the release fails the build (links inside it, which `npm ci` makes, are fine: every link of such a file must be inside the tree), the tree is made root-owned without following links, and every path root writes to must be a real file or directory (a symlink there fails the build). Then the release is made read-only, flushed to disk (`syncfs`; an unflushed release can come back with empty files after a power cut, and the boot-time resume may go forward to it) and renamed to `releases/<tag>`. A failed build is deleted and notified (once per tag and reason); the running app is never touched, and the build is tried again the next night.
7. Switch, journalled: check the disk again (the build took a while), pause syncs (`state/sync-paused`) and health alerts (maintenance flag), stop the app, copy the database with `VACUUM INTO` to `shared/pre-update/`, `quick_check`, fingerprint (size, sha256, schema) and fsync it, repoint `current` atomically (rename, then fsync of its directory; either failing aborts or holds the switch), start the app (it runs any migrations on first start). The unit's effective environment is checked again after the build (a mismatch refuses before anything is stopped) and right before the new release starts, also when a switch is resumed (a mismatch rolls back without starting it). A start the unit skips (`ExecCondition=`) or that leaves the unit inactive counts as a failed start. Right after the start the unit's `MainPID` and `NRestarts` are recorded.
8. Verify `/api/health`: a healthy answer within 3 minutes, then 3 consecutive healthy answers 20 s apart. Healthy means HTTP 200, status `ok` or `degraded`, `version` equal to the tag and, from v1.3.0, the sync gate reported enabled on the right paths (`pathsSha256`) and `paused: true` (older releases report neither). The unit's `NRestarts` is read right before the start, and its `MainPID` and `NRestarts` right after it; a stop that lands in a crash loop's `RestartSec` wait does not reset `NRestarts`, and the next start keeps it, so a stopped unit with `NRestarts` above 0 is `systemctl reset-failed` first (it must read 0 then, or the start fails); right after the start `NRestarts` must be 0, or unchanged with the same `MainPID`, otherwise the app restarted before the first read and the release fails. They must not change until `verified` is journalled: a crash that `Restart=` recovers from during verification still fails the release, and so does a start after which systemd reports no running `MainPID` (or nothing readable). That baseline, with the pre-start count, is also written into the journal with the boot id: a run that resumes the switch in the same boot first compares the unit with it and rolls back if the app stopped or restarted since, or if the baseline is missing or incomplete (each field is checked on its own: a journal with `MAINPID` but no `NRESTARTS` is read, and rolls back), whatever runs now (ambiguity rolls back, it never commits); after a reboot the resume's own start is watched instead. Then the commit is journalled, `previous` points at the old release, syncs resume, the journal is removed, the ops scripts in `bin/` are refreshed from the same commit the release was built from, and "Updated vA → vB" is sent.
9. Roll back on failure: stop the app, point `current` back, copy the pre-update copy into `shared/data/` as a staged file, `quick_check` it, compare its sha256 with the one recorded at the snapshot and fsync it (no live file is touched until that succeeded), move the failed version's `price-checker.db`, `-wal` and `-shm` into `shared/data/failed-update-<stamp>-<tag>/`, rename the staged copy into place (same filesystem, instant), fsync the restored database, the data directory and the `failed-update-*` directory (if that fails, the rollback is held with the app stopped; a resumed run flushes again before it moves on), start and verify again, resume syncs, then remove the journal (unlink, then fsync of `shared/state`). If `current` cannot be pointed back durably (the rename or the fsync of its directory fails) or the journal cannot be removed, the rollback is held with an urgent alert, and the start permit stays until the journal's removal is on disk. If the journal was unlinked but the fsync failed, the rollback itself is finished (old release running on the restored database): the urgent alert says so, to check the disk and **not** to run `--rollback` (there is nothing left to resume; it would roll back the old release as well). The tag goes into `/var/lib/price-checker-update/failed-tags` so later runs skip it. If the old release is not healthy either, the app is left stopped, the journal and the sync pause are kept, and an **urgent** "rollback FAILED" alert is sent; the next run (or `--rollback`) retries the rollback.
10. Keep 3 releases (always `current` and `previous`), the newest 3 pre-update copies and the newest 2 `failed-update-*` directories (never the only copy a pending switch still needs).

**Downtime.** The app is down from the stop to the first healthy answer: the database copy (tens of seconds for a database of about 550 MB) plus one start, about a minute. Syncs are paused from just before the stop until the 3 health probes have passed, about 1 to 2 minutes more. A rollback adds another stop, a second copy of the database (staging) and start, and another round of probes: count on up to 5 minutes in all.

**What a rollback loses.** The pre-update copy is taken with the app stopped, and syncs are refused (503) for the whole switch, so a Celigo sync is never lost by a rollback: refused calls are retried and land in the restored database. What the restored database does not have is anything else written to the new release while it was being verified: an admin edit, a CSV import, a settings change, activity log rows. Those stay in `shared/data/failed-update-<stamp>-<tag>/price-checker.db`. Syncs stay paused for as long as the switch journal exists, however long that is, so an interrupted switch never accepts a sync that a later rollback could drop; the price is that syncs stay refused until the switch is resolved (at boot by `price-checker-update-resume`, otherwise by the next run or `--resume`).

### Syncs during a switch

While `shared/state/sync-paused` exists and is less than 30 minutes old, the app answers `POST /api/sync/products` with **HTTP 503** and `Retry-After: 300`, after checking the API key (a wrong key still gets 401). It writes nothing and logs one activity row with outcome `paused` (level info). Kiosk lookups, `/api/health` and the admin pages are not affected by the pause. While the app is stopped, nginx answers 502 for every request. The file is created by the updater and by the migration before the app is stopped, and removed after a commit or a completed rollback (also by the crash recovery). The app reads its path from `SYNC_PAUSE_FILE` (set by the migration's drop-in and in [deploy/price-checker.service.example](../deploy/price-checker.service.example)); unset, there is no pause, and the updater refuses to switch releases: before every update it checks that the running app reports the gate on (`/api/health`, `syncGate`, which shows a sha256 of the flag and journal paths, not the paths) and that the unit's environment for the next start sets the same paths, and the new release must report the same gate, and syncs paused, during verification. If the app cannot check the flag or the journal (any error but "no such file"), it pauses syncs. A flag more than 30 minutes old is ignored on its own, but **syncs stay paused whatever the age while the switch journal `shared/state/switch-in-progress` exists** (`SYNC_PAUSE_JOURNAL` overrides its path): until a switch is committed or rolled back, a rollback (database included) is still possible, and a sync accepted then would be lost. The updater removes the flag only after the commit or the rollback is journalled, then the journal.

**Where the setting may live.** The updater takes `SYNC_PAUSE_FILE` and `SYNC_PAUSE_JOURNAL` only from the unit's own `Environment=` lines (as systemd has them loaded: `busctl get-property org.freedesktop.systemd1 /org/freedesktop/systemd1/unit/price_2dchecker_2eservice org.freedesktop.systemd1.Service Environment`), and both must be set there. It does not parse environment files: it refuses to update while any `EnvironmentFile=` of the unit (`.env` included) contains the text `SYNC_PAUSE_` anywhere, comments included, while a required `EnvironmentFile=` (no leading `-`) cannot be read, while a path uses glob characters, while `UnsetEnvironment=` or `PassEnvironment=` names either key, while the service manager's environment has one (`systemctl set-environment`; undo with `systemctl unset-environment`), or while a `.env*` file that `next start` loads from the release contains `SYNC_PAUSE_`; an empty value counts as not set. If your `.env` has such a line (or a comment copied from an older `.env.example`), move it to a drop-in:

```bash
sudo grep -n SYNC_PAUSE_ /opt/pricechecker/shared/.env        # every line it reports must go
sudo sed -i '/SYNC_PAUSE_/d' /opt/pricechecker/shared/.env
sudo systemctl edit price-checker    # add, under [Service]:
#   Environment=SYNC_PAUSE_FILE=/opt/pricechecker/shared/state/sync-paused
#   Environment=SYNC_PAUSE_JOURNAL=/opt/pricechecker/shared/state/switch-in-progress
sudo systemctl daemon-reload
systemctl show -p Environment --value price-checker | tr ' ' '\n' | grep SYNC_PAUSE_
```

The migration's drop-in and the example unit already set it there; the change takes effect at the app's next start (the updater's own restart is enough).

**Expect Celigo errors during the window.** Celigo retries 5xx answers; calls that still fail show up as errors in the flow's run history (503 "sync paused" or 502 from nginx) around 03:30 on nights with an update. They need no action when the next run succeeds; Celigo's delta export picks up the records again. In the app the refused calls are on the activity page as `paused`.

### Crash safety

The switch writes `shared/state/switch-in-progress` (atomically: temp file, fsync, rename, fsync of the directory) at every step: the old and new tag, the pre-update copy with its size, sha256 and schema fingerprint, and the phase (`stopped`, `snapshotted`, `switched`, `started`, `verified`, `committed`, then the rollback phases). A phase is written **before** the step it announces when the step cannot be undone silently: `switched` before `current` moves, `started` before the new release starts, `committed` before syncs resume, `rb-started` before the old release starts on the restored database. If a journal write fails (disk full), a switch that has not started is aborted; one that has started, or is being resumed, or whose `current` already points at the new release, is held as it is (new release running, syncs paused, urgent alert, exit 2) until a human runs `--resume`. The journal is removed only after a commit, or after a rollback that completed and was verified: unlinked, then `shared/state` is fsynced, and only then is the start permit removed; if either step fails, the switch is held with an urgent alert. Every run, `--rollback` and `--resume` check for it right after taking the lock:

- the disk wins over the journal: if `current` already points at the new release, the switch happened, whatever earlier phase the journal shows;
- interrupted before the switch: the app is restarted on the old release (stopped first); the pre-update copy is kept (pruned later);
- interrupted after the switch, not yet verified: the app is stopped, started again on the new release and verified, then committed if healthy, rolled back (database included) otherwise; `--rollback` rolls back;
- interrupted after `verified`: the new release ran healthy, so it is restarted and committed; if it is no longer healthy, or with `--rollback`, it is rolled back like any uncommitted switch, database included (syncs were still paused, so nothing a rollback drops came from Celigo);
- interrupted after `committed`: only forward, even with `--rollback` (syncs may have resumed): the release tree and `current` were flushed to disk before `committed` was written; if `current` does not point at the new release it is pointed back, the app is (re)started and verified, then the commit is finished. If the committed release is not healthy, nothing is rolled back automatically: the journal and the sync pause are kept and an urgent alert is sent (exit 2);
- interrupted during a rollback: the rollback is continued from where it stopped. A database that the journal says is restored is checked first, never assumed: it must exist, pass a read-only `quick_check`, have the pre-update copy's schema and, before the old release has opened it, its exact size and sha256. Otherwise it is restored again. A staged copy is checked again (`quick_check`, sha256) before it is renamed into place; if it fails, it is staged again from the pre-update copy (itself checked), and if that fails too the switch is held with an urgent alert. When the failed version's files are moved aside, `-wal` and `-shm` go first and the main database last, so an interruption never leaves a WAL beside a database it does not belong to. A database found already restored is fsynced again (with its directories) before the rollback moves on or starts the app.
- `current` missing (lost to a crash): it is recreated from the journal when the release the journal points at is intact (a real directory with `package.json` of that version and `.next/BUILD_ID`): the new release from `switched` on, the old one before that and during a rollback. Otherwise the run refuses and a human checks.

The run that finishes an interrupted switch does nothing else; the next run looks for updates again. Recovery runs even with `AUTO_UPDATE=off`, and even when the configuration is invalid (a bad `AUTO_UPDATE` value, a non-numeric tuning value, a bad alert setting, a root config with unsafe ownership or permissions): with a journal pending, the run logs a warning, uses safe defaults (no signature-free deploys, no new update), resolves the switch, sends an alert about the configuration, and then exits with an error (1) until it is fixed, also after a successful recovery or a resumed manual rollback. A journal that does not make sense (unknown phase, paths outside `shared/`) is not acted on: the run sends an urgent alert and stops, and a human checks the app and removes the file.

**At boot, and the start permit.** While the journal exists, the app's unit starts only with the updater's **start permit** `/run/price-checker/updater-start`. Its `ExecCondition=` (in [deploy/price-checker.service.example](../deploy/price-checker.service.example) and in the migration's drop-in) runs as root (`+`) and lets a start through when:

- there is no journal; or
- the permit names a live process (PID and its start time from `/proc`, so a reused PID does not count) that has `/opt/pricechecker/bin/auto-update.sh` as one exact argument of its command line: the run that holds the deploy lock and owns the switch; or
- the permit is a **hold permit** and the journal is byte for byte the one it was written for (sha256).

Anything else is skipped (not failed), including when `shared/state` cannot be read. Only the run that holds the lock and is switching writes the permit (dry runs and runs waiting for the lock never touch it); it records the PID, start time, target tag and phase, stays in place while that run owns the switch, so `Restart=` brings a crashed release back during verification, and is removed by that run only (when it stops the app, and when the journal goes). A run that dies mid-switch leaves a permit naming a dead process, which lets nothing start: the app is not restarted after a crash until the switch is resumed. When a run stops on purpose with the journal kept and the app still running (a held switch), it leaves a hold permit instead: systemd restarts the app after a crash while the journal stays as it is, but a reboot empties `/run`, and the app then stays down until `--resume`. The same holds when the updater cannot stop the app (`systemctl stop` fails or the unit stays active): it writes its permit again, and a hold there leaves a hold permit, so the app that is still running keeps its crash restarts. The urgent alerts say which case applies.

So after a crash or power cut mid-switch, neither the new release (unverified) nor the old one (its database may be half restored) starts at boot by itself. `price-checker-update-resume.service` (installed and enabled by the migration; [deploy/price-checker-update-resume.service.example](../deploy/price-checker-update-resume.service.example)) runs `auto-update.sh --resume` once the network is up (`After=network-online.target`, for the alerts), only when the journal exists (`ConditionPathExists`), and that run starts the right release with its own permit. It is deliberately not ordered against the app: `Before=price-checker.service` would make the app's start wait for the resume run, which itself starts the app (a deadlock), and `After=` is not needed because the app does not start while the journal exists. `--resume` resolves the journal and does nothing else: no fetch, no new update, whatever `AUTO_UPDATE` says; without a journal it exits 0. Any other exit of a real `--resume` (a held switch, a lock timeout, a failed rollback) sends one urgent alert naming `journalctl -u price-checker-update-resume`; a resume that completed a rollback (the journal is gone, "Rolled back" is sent), aborted a switch that had not switched yet (the old release verified healthy and the journal's removal on disk; "Update aborted" is sent), or resolved the switch and then exits for a configuration error (which has its own alert) does not. Both units restart a run killed by a signal or a timeout (`Restart=on-abnormal`, 60 s apart, at most 3 times an hour); a run that exits with an error is not restarted.

```bash
sudo /opt/pricechecker/bin/auto-update.sh --resume   # finish an interrupted switch now (after an urgent alert)
systemctl status price-checker-update-resume          # did it run at the last boot?
```

### Settings

In `/opt/pricechecker/shared/.env`. The script reads only these keys from the file and never executes it; the same variable in the environment wins.

| Variable | Default | Meaning |
|----------|---------|---------|
| `AUTO_UPDATE` | `off` | `on`: update automatically. `notify`: only send "vX.Y.Z available". `off`: do nothing (an interrupted switch is still finished). |
| `AUTO_UPDATE_PIN` | unset | `vX.Y.Z`: never update past this tag. |
| `ALERT_WEBHOOK_URL`, `ALERT_WEBHOOK_FORMAT`, `ALERT_AUTH_TOKEN`, `ALERT_NAME` | | Same as the health alerts ([§9](#alerts-on-status-changes)), same sending code (`scripts/lib/notify.sh`). Without a URL the messages are only logged. |
| `HEALTH_URL` | `http://127.0.0.1:3100/api/health` | Health endpoint to verify. |
| `SQLITE_PATH` | `/opt/pricechecker/shared/data/price-checker.db` | The database the switch copies and restores. |

In `/etc/price-checker/auto-update.conf` (root-owned, not writable by group or others, otherwise the updater refuses to run; parsed, never executed; these keys are taken only from this file, never from `.env` or the environment):

| Variable | Default | Meaning |
|----------|---------|---------|
| `AUTO_UPDATE_REPO_URL` | the public GitHub `https` URL of this project | Repository the tags are fetched from. Never taken from a checkout's `origin`. |
| `AUTO_UPDATE_ALLOWED_SIGNERS` | unset | Path of an ssh allowed-signers file; must be root-owned and not writable by group or others. Setting it turns signature checks on. |
| `AUTO_UPDATE_VERIFY_SIGNATURES` | `1` with a signers file, else `0` | `1`: deploy only tags with a valid SSH signature from `AUTO_UPDATE_ALLOWED_SIGNERS`. `0` turns the checks off; every run then logs "tag signatures are not verified". |
| `AUTO_UPDATE_ALLOW_UNSIGNED` | `0` | `1`: allow `AUTO_UPDATE=on` without signature checks (logged as a warning on every run). Otherwise `AUTO_UPDATE=on` without them is refused and alerted once. `notify`, `--rollback` and `--resume` are never refused. |

In the app's unit: `SYNC_PAUSE_FILE=/opt/pricechecker/shared/state/sync-paused` and `SYNC_PAUSE_JOURNAL=/opt/pricechecker/shared/state/switch-in-progress` (see [Syncs during a switch](#syncs-during-a-switch)). If the running app does not report it in `/api/health` (or, before 1.3.0, the unit does not set it), the updater refuses to switch releases and alerts "not started" (once per tag and reason).

Tuning, environment only (for example in a drop-in for the auto-update unit): `VERIFY_TIMEOUT` (180 s to the first healthy answer), `VERIFY_PROBES` (3) and `VERIFY_PROBE_INTERVAL` (20 s), `BUILD_TIMEOUT` (2700 s), `FETCH_TIMEOUT` (300 s), `LOCK_WAIT` (1800 s), `KEEP_RELEASES` (3), `KEEP_DB_BACKUPS` (3), `KEEP_FAILED_DB` (2), `BUILD_USER` (`pricechecker-build`; never root or the app user), `BUILD_PATH` (system `PATH` for the build), `UPDATER_START_FLAG` (`/run/price-checker/updater-start`; must match the app unit's `ExecCondition=`), `RESUME_UNIT` (`price-checker-update-resume`), `CRON_ALLOW`, `CRON_DENY`, `AT_ALLOW`, `AT_DENY` (`/etc/cron.allow` …), `CRON_SPOOL_DIRS` (`/var/spool/cron/crontabs /var/spool/cron/tabs /var/spool/cron`).

Messages: "Updated vA → vB"; "Update to vB failed during build (live app unchanged …)"; "Update to vB failed health check, rolled back to vA: <reason> … <log tail>"; "URGENT: update to vB failed … and the rollback to vA failed …" (ntfy priority urgent); "vB available" (notify mode); "Update to vB not started: <reason>"; "Auto-update could not check for new releases" (fetch failed). Build, preflight and fetch failures are sent once per tag and reason: the same failure the next night is only logged; a new tag or a different reason alerts again. An alert counts as sent only when the webhook accepted it (curl succeeded, HTTP 2xx); a failed or timed-out POST is sent again by the next run (the notify-mode "vB available" likewise).

### Tag signatures

Required for `AUTO_UPDATE=on` (unless `AUTO_UPDATE_ALLOW_UNSIGNED=1`): deploy only tags signed with a known SSH key. Only SSH signatures count: a tag whose object carries any other signature block (PGP, X.509), alone or next to an SSH one, is skipped, and git is told not to call gpg at all, so a key in root's GnuPG keyring never makes a tag valid.

1. Maintainer, once: sign tags with an SSH key: `git config --global gpg.format ssh` and `git config --global user.signingkey ~/.ssh/id_ed25519.pub`. Release tags are then made with `git tag -s vX.Y.Z -m "vX.Y.Z"` (instead of `-a`). Check with `git tag -v vX.Y.Z`.
2. VM: an allowed-signers file with the maintainers' public keys, one line each:
   ```bash
   echo 'maintainer@example.com namespaces="git" ssh-ed25519 AAAA…' | sudo tee /etc/price-checker/allowed_signers
   sudo chmod 644 /etc/price-checker/allowed_signers
   ```
3. VM: turn it on in `/etc/price-checker/auto-update.conf` (the signers line alone turns the checks on):
   ```text
   AUTO_UPDATE_ALLOWED_SIGNERS=/etc/price-checker/allowed_signers
   ```
4. `sudo /opt/pricechecker/bin/auto-update.sh --dry-run` shows which tag would be deployed. Unsigned tags, or tags signed by another key, are skipped with a log line ("skipping …: no valid signature from … (on an annotated tag object of that name)"); the highest valid one below them is still deployed.

Turn it on only once every tag above the running release is signed; otherwise those tags are never deployed.

### Logs and status

```bash
systemctl list-timers price-checker-auto-update.timer      # next run
journalctl -u price-checker-auto-update -n 100 --no-pager   # last runs (build output prefixed "build:")
sudo ls /var/lib/price-checker-update/logs/                 # one file per run, newest 30 kept
sudo cat /var/lib/price-checker-update/failed-tags          # tags that were rolled back
sudo cat /opt/pricechecker/shared/state/switch-in-progress  # only while a switch is in progress or interrupted
readlink /opt/pricechecker/current /opt/pricechecker/previous
sudo /opt/pricechecker/bin/auto-update.sh --dry-run          # what the next run would do; changes nothing
```

The unit exits 0 when it updated or had nothing to do, 1 when an update failed (the app was left on, or put back on, the old release) and 2 when the rollback failed too (app stopped, journal kept) or a switch was held half way (journal kept, syncs paused; urgent alert says which).

### Pause, update now

- **Pause:** set `AUTO_UPDATE=off` (or `notify`) in `shared/.env`; it applies from the next run. Or stop the timer: `sudo systemctl disable --now price-checker-auto-update.timer`.
- **Update now:** `sudo systemctl start price-checker-auto-update` (follows `AUTO_UPDATE`). With updates paused: `sudo AUTO_UPDATE=on /opt/pricechecker/bin/auto-update.sh`.
- **Retry a tag that was rolled back:** fix the cause, then `sudo AUTO_UPDATE=on /opt/pricechecker/bin/auto-update.sh --retry-failed`, or delete its line from `/var/lib/price-checker-update/failed-tags` and let the timer retry. A newer tag is tried anyway.
- **After an urgent "rollback FAILED":** the app is stopped. Look at the log, fix the cause (disk full, a broken old release), then `sudo /opt/pricechecker/bin/auto-update.sh --rollback` finishes the rollback (or wait for the next run).
- **After an urgent "stopped half way":** a journal write failed after the switch (disk full?); the new release runs, syncs are paused. Fix the cause, then `sudo /opt/pricechecker/bin/auto-update.sh --resume`.

### Deploy or pin a version by hand

- **Pin:** `AUTO_UPDATE_PIN=v1.3.0` in `shared/.env` keeps the VM at most on v1.3.0 (it still updates up to it).
- **Deploy one specific newer tag now:** `sudo AUTO_UPDATE=on AUTO_UPDATE_PIN=v1.3.0 /opt/pricechecker/bin/auto-update.sh`. This is the manual deploy: same build, backup, health check and rollback as the nightly run. Don't build by hand in `releases/`.
- The updater only moves forward; going back is a rollback (below).

### Roll back by hand

```bash
sudo /opt/pricechecker/bin/auto-update.sh --rollback
```

It takes the lock, stops the app, points `current` at `previous` (and `previous` at the abandoned release), starts the app and checks health, and records the abandoned tag in `failed-tags` so the nightly run doesn't install it again. If an interrupted switch is pending and not yet committed, it finishes that switch backwards instead (database included) and stops; a committed one only goes forward. When the older release does not answer healthy after a plain `--rollback`, or `current` was repointed but the fsync of its directory failed (the change may not survive a power cut), the journal it wrote, the start permit and the sync pause are kept, an urgent alert is sent and it exits 2; fix the cause, then `--resume`. The journal goes only once `current` is on disk and the older release answered healthy. **It does not restore the database otherwise:** the older release runs on the database as the newer one migrated it, which works for this app's additive migrations. If the newer release damaged data, restore its pre-update copy as well, with the [Restore](#restore) procedure: in step 2 use `cp /opt/pricechecker/shared/pre-update/price-checker-<stamp>-<old>-to-<new>.db "$WORK/restore.db"` instead of the `gunzip` line. Changes since the update are then lost; catch up as in step 5.

To go back further than `previous`, as root: `systemctl stop price-checker`, `ln -sfn releases/vX.Y.Z /opt/pricechecker/current.new && mv -T /opt/pricechecker/current.new /opt/pricechecker/current`, `systemctl start price-checker`, then set `AUTO_UPDATE_PIN=vX.Y.Z` (or `AUTO_UPDATE=off`) so the next night doesn't move it forward again.

### Releasing (maintainers)

**A tag `vX.Y.Z` on `main` ships to every VM with `AUTO_UPDATE=on` that night.** So:

1. Bump the version in `package.json` and the root of `package-lock.json` (`npm version X.Y.Z --no-git-tag-version`), and add the `CHANGELOG.md` section. `APP_VERSION` (`src/lib/version.ts`) comes from `package.json`. The updater skips a tag whose `package.json` has another version (logged, no alert; a lower valid tag is still deployed), and checks that `/api/health` reports the tag's version after the switch; a release that reports another one is rolled back.
2. Merge to `main`, then tag the merge commit and push the tag: `git tag -a vX.Y.Z -m "vX.Y.Z" && git push origin vX.Y.Z` (`git tag -s` when the VMs verify signatures).
3. Only stable `vX.Y.Z` tags reachable from `main` are deployed. Use a pre-release tag (`vX.Y.Z-rc.1`) for anything that should not ship. Never move or delete a released tag.
4. Releases must build with `npm ci && npm run build` and start with `npm run start`, with no `.env` at build time and without writing outside the release directory. At runtime a release may write only `.next/cache` inside its directory. Migrations must run on start and keep the previous release working on the migrated database (additive changes), because a manual `--rollback` keeps it.
5. Changes to `scripts/auto-update.sh`, `health-alert.sh`, `backup-db.sh` or `lib/notify.sh` reach the VM's `bin/` after the first successful update to that tag, and run from the following night.
