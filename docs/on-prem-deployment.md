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

Copy [`.env.example`](../.env.example) to `.env` on the server:

| Variable | Purpose |
|----------|--------|
| `SYNC_API_KEY` | **Required in production.** Strong secret; sync requests must send `x-sync-key` matching it. If unset, a production server rejects every sync with `503`. |
| `SQLITE_PATH` | Optional override for DB file (default `./data/price-checker.db` under the app directory). |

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

### Automatic updates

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

### Admin UI (`/admin`)

The admin panel requires a username and password (manage accounts at `/admin/users` or with `npm run users`). Sessions expire after 12 hours of inactivity, failed sign-ins are throttled, and removing a user or changing their password ends their sessions. Still restrict access to the LAN/VPN (nginx `allow`, management VLAN), and prefer serving it over HTTPS so credentials don't cross the network in plain text.

## 6. nginx and systemd

- Example reverse proxy: [deploy/nginx-price-checker.conf.example](../deploy/nginx-price-checker.conf.example) (Let’s Encrypt paths—run `certbot` for your public hostname).
- Example service unit: [deploy/price-checker.service.example](../deploy/price-checker.service.example)

After `npm run build`, run `npm run start` (or the systemd unit) so Node listens on **3100**; nginx proxies `https://…/api/sync/products` to `http://127.0.0.1:3100`.

**Upgrades:** stop the app (`systemctl stop price-checker`) before `npm ci && npm run build`, and start it again afterwards, as the restore procedure in [§9](#restore) does. `next build` loads the database module in parallel workers, and the first start after an upgrade may run migrations that build indexes over the large `api_activity` table. With the old app still writing, they compete for the write lock. The app waits up to 30 s for a lock (`busy_timeout`); a longer wait fails with `SQLITE_BUSY`. Back up the database first (`scripts/backup-db.sh`).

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

Configure in `/opt/pricechecker/.env`:

| Variable | Meaning |
|----------|---------|
| `ALERT_WEBHOOK_URL` | Incoming-webhook URL. When unset, transitions are only logged to the journal. |
| `ALERT_WEBHOOK_FORMAT` | `json` (default) sends `{"text":"…"}`, which works with Slack-compatible webhooks: Slack, Mattermost, Rocket.Chat, Discord (append `/slack` to the Discord webhook URL), and Microsoft Teams incoming webhooks. `text` sends the message as a plain-text body, which is what ntfy-style endpoints expect (`ALERT_WEBHOOK_URL=https://ntfy.example/price-checker`). |
| `ALERT_AUTH_TOKEN` | Optional. Sent as `Authorization: Bearer <token>`, e.g. an ntfy access token (`tk_…`) for a topic that requires login. With `text` format, ntfy alerts also get a title, priority (urgent when down) and tags. |
| `ALERT_NAME` | Label at the start of each message (default `price-checker@<hostname>`). |
| `ALERT_CONFIRM_RUNS` | Consecutive non-ok checks before a degraded/down alert (default `2`; `1` alerts on the first bad check). |
| `HEALTH_URL` | Defaults to `http://127.0.0.1:3100/api/health`. |

The webhook URL and the token are handed to curl as a config on stdin, so neither shows up in the process list (`ps`). Backslashes and double quotes in them are escaped. A value containing a newline or carriage return is refused: the script logs an error and exits 1 without sending.

If the webhook POST fails, the script exits 1 (the unit shows failed) and keeps the old status, so the alert is retried 5 minutes later. If the app doesn't answer at all, that counts as `down`.

Test it once: `sudo systemctl start price-checker-health-alert && journalctl -u price-checker-health-alert -n 5`. To force a test message, write a different status into the state file first (`echo degraded | sudo tee /var/lib/price-checker-health/health-status`); the recovery message is sent on the next run.

### Nightly backups

`scripts/backup-db.sh` makes an online copy with `sqlite3 <db> "VACUUM INTO '…'"` (safe while the app is running: it reads one consistent snapshot, writers carry on, and the copy never restarts because of them; the copy is also compacted), checks the copy with `PRAGMA quick_check`, gzips it to `price-checker-YYYYmmdd-HHMMSS.db.gz`, copies `public/kiosk-screensaver.png` next to it if present (a failed logo copy only logs a warning, and retention and rsync still run), and keeps the newest `BACKUP_KEEP` of each. With `BACKUP_REMOTE` set it also rsyncs the newest files off the VM. Any failure exits non-zero, so the timer unit shows **failed** (check with `systemctl list-timers` / `systemctl --failed`, or alert on it).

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
| `BACKUP_REMOTE` | unset | rsync destination such as `backup@nas:/srv/backups/price-checker`. Uses ssh in batch mode: create a key for the service user (`sudo -u pricechecker ssh-keygen -t ed25519`, file under `/opt/pricechecker/.ssh/`), authorize it on the target, and connect once by hand (`sudo -u pricechecker ssh backup@nas true`) to accept the host key. Old files on the remote are not pruned; rotate them there. |
| `SQLITE_PATH` | `<app>/data/price-checker.db` | Same variable the app uses. |

Disk: a copy needs about the size of the database (≈550 MB) of free space while it is compressed. A gzipped copy is usually much smaller, and 14 are kept. A backup of a database that size takes tens of seconds and runs at idle I/O priority. The example unit stops a backup that is still running after 30 minutes (`TimeoutStartSec=30min`, e.g. a stalled rsync), and the unit then shows failed.

### Restore

Run the whole procedure in one root shell, so the variables carry from step to step. The backup holds the admin password hashes, so every copy stays private (`umask 077`, a `mktemp -d` work directory, never a fixed `/tmp` path).

```bash
sudo -i
umask 077
BACKUP=/var/lib/price-checker-backups/price-checker-YYYYmmdd-HHMMSS.db.gz   # the one to restore
DATA=/opt/pricechecker/data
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
   install -o pricechecker -g pricechecker -m 644 /var/lib/price-checker-backups/kiosk-screensaver-YYYYmmdd-HHMMSS.png /opt/pricechecker/public/kiosk-screensaver.png
   ```

   The app switches the restored file back to WAL mode on open and runs any pending migrations.

5. Catch up on changes since the backup: re-run the Celigo flow for the gap (or a full export), or import a full NetSuite CSV on `/admin/upload` (9 MB upload limit; a full catalog export of about 41k items measured about 5.4 MB). Then run the NetSuite compare on `/admin/data-quality/compare` to confirm nothing is missing. Once you're satisfied, remove the work copy and the rollback directory: `rm -rf -- "$WORK" "$ROLLBACK"`.

#### Undo an aborted step 3

If step 3 printed ABORT, some live files moved and at least one did not. The files still in `$DATA` are part of the live database (a `-wal` there can hold committed data). **Do not delete anything.** The block below moves back only what moved, never overwrites, and starts the app only if every original file is back; otherwise it stops and leaves the app stopped for you to resolve by hand. After starting the app it checks health and prints `OK:` only for HTTP 200 with status `ok` or `degraded`; otherwise it prints `STOP: health check failed` and exits non-zero, leaving the app running for you to inspect.

```bash
DATA=/opt/pricechecker/data
# Same shell as step 3: $ROLLBACK is already set and is kept. New shell: set it from
#   ls -d /opt/pricechecker/data/pre-restore-*
ROLLBACK="${ROLLBACK:-/opt/pricechecker/data/pre-restore-...}"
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

Use this only after step 4 installed the restored file, to return to the database as it was before the restore. In a new shell, find the rollback directory with `ls -d /opt/pricechecker/data/pre-restore-*`. The block sets the restored files aside (never deletes them), moves every original back, and starts the app only if all of that succeeded. On any failure it stops with the app stopped, so SQLite never opens a database beside the wrong `-wal`. After the start it checks health the same way as restore step 4 and prints `OK:` only for HTTP 200 with status `ok` or `degraded`; otherwise `STOP: health check failed`, with the app left running for you to inspect.

```bash
DATA=/opt/pricechecker/data
# Kept if already set in this shell; otherwise set it from: ls -d /opt/pricechecker/data/pre-restore-*
ROLLBACK="${ROLLBACK:-/opt/pricechecker/data/pre-restore-...}"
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
