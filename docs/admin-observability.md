# Admin observability

## Pages (all require admin login)

| Path | Purpose |
|------|---------|
| `/admin` | Sync health: 24h ok/error counts, error rate, last successful sync, product total, new products (7d), 14-day daily charts. |
| `/admin/activity` | Activity/audit log. Filters: level, route, status (`400` or `4xx`), UTC date range, free text (message, item id, SKU, barcode, request id). "Show" expands metadata, `detail_json`, and the stored payload. "Export CSV" downloads the filtered set (max 100,000 rows). |
| `/admin/sync-errors` | Rejected `/api/sync/products` calls grouped by NetSuite internal id (Celigo's traceKey): count, first/last seen, latest reason, NetSuite link, and whether the item is now in the catalog. |
| `/admin/data-quality` | Barcode conflicts grouped by UPC (single-record sync outcomes, plus the `barcodeConflicts` list on batch syncs and CSV imports; each batch request records only its first 25 (sync) or 100 (CSV) conflicts), products priced $0 or less, products not seen in N days (`?days=`, default 30), the latest NetSuite compare summary, and recent price changes (`?history=<id or barcode>`). |
| `/admin/data-quality/compare` | NetSuite compare report: upload a full item export and compare it with the catalog. Dry run. |
| `/admin/settings` | Retention settings, row count, last prune, "Prune now". |
| `GET /api/admin/activity/export` | CSV export; same query parameters as `/admin/activity`. Returns 401 without a session. |
| `POST /api/admin/compare-csv` | Compare report API (multipart `file`). Returns the summary and every list as JSON. Returns 401 without a session. |
| `GET /api/health` | Unauthenticated health summary for local monitoring. See [Health endpoint](#health-endpoint). |

## What gets logged

Every `api_activity` row has `route, method, status, level, message, detail_json`, plus:

| Column | Meaning |
|--------|---------|
| `outcome` | `created`, `updated`, `merged`, `batch`, `rejected`, `invalid_json`, `unauthorized`, `db_error`, `login`, `login_failed`, `logout`, `export`, `pruned`, `ok`, ... |
| `item_id`, `barcode`, `sku` | NetSuite internal id / UPC / item name when known, including on rejected records. |
| `reason` | Why a request was rejected, e.g. `missing: barcode (UPC)`. |
| `duration_ms` | Handler time. |
| `request_id` | `X-Request-ID` from nginx if present, otherwise a generated UUID. |
| `client_ip` | `X-Real-IP` (set by nginx), else the first `X-Forwarded-For` hop. |
| `actor` | Admin username for admin actions; the attempted username for failed logins (passwords are never stored). |
| `payload_json` | Only on rejected sync calls: the request body with secret-looking keys redacted, capped at 8 KB. The `x-sync-key` header is never stored. |

Successful barcode lookups are still not logged.

## NetSuite compare report

Upload a **full** NetSuite item export: every item that should be in the catalog, in the same CSV format the importer accepts (`internalid, Display Name, Sales Description, Item Name (Variant), Price (Variant), …, UPC Code (Variant), …, Last Modified`). Use an export without the filters of the delta saved search, otherwise items those filters drop show up as "local but not in export". The report is keyed by NetSuite internal id, with the UPC as secondary key, and writes no products. When an id appears on more than one row, the per-id comparison uses the row the importer would keep (same precedence as `normalizeImportBatch`: newest Last Modified, then the more complete row). The shared-UPC and duplicate-id lists are built from every raw row, before that de-dup.

| List | Meaning |
|------|---------|
| Missing locally | Ids in the export with no local product. "Importable: no" means the sync and the importer would reject the row as it is (no UPC, no price, …). The problem column also notes a placeholder UPC, and an id the importer would drop because another id in the export keeps its UPC. |
| Local, not in export | Local products whose id isn't in the export: likely inactive or removed in NetSuite. The app never deletes these by itself. |
| Price differences | Same id, different retail or wholesale price (delta = export − local). |
| UPC mismatches | Same id, different UPC. A note flags "differs only by leading zeros" (usually the export was opened and saved in a spreadsheet) and when another item holds the export UPC locally. Placeholder UPCs are never counted here. |
| Shared UPCs | One UPC on more than one id anywhere in the export, including rows that repeat an id. Only one product can own a UPC locally, so these overwrite each other. |
| Placeholder UPCs | Ids whose export or local UPC is a placeholder (`0`, `NO UPC`). The importer accepts these as they are, but a scan can't find them, and only one item can hold each placeholder locally. They are their own category, not rejections. |
| Missing data / duplicate ids | Rows missing a UPC, a price, a name, or an id (the sync and the importer reject these), and every row that repeats an id, marked "duplicate id" with that losing row's own UPC and price. |

The page shows the first 200 rows of each list; "Download CSV" has all of them. UPCs are never converted to numbers, so leading zeros are kept in the downloads. A spreadsheet app may still strip them on open unless you import the column as text. Only the latest summary (counts, time, file name, admin) is stored, in `app_settings` under `netsuiteCompareLastSummary`. Every run is written to the activity log (`outcome = compare`). The limit is 9 MB (under the proxy's 10 MiB request cap), same as CSV import. For scale, a full catalog export of about 41k items measured about 5.4 MB. A larger upload is refused with HTTP 413 from its `Content-Length` header, before the handler reads or parses the body. (The Next.js auth proxy in front of `/api/admin/*` still buffers up to its own 10 MiB limit first.) Only one compare runs at a time; a second one started meanwhile gets HTTP 429 ("Another NetSuite compare is already running"). About 40k rows take about a second, and the server is busy for that time (syncs arriving then wait for it). In the worst case, when nearly every row differs, the response is around 10 MB.

## Price history and last seen

- `product_price_history` gets a row whenever a sync (`source = sync`) or CSV import (`source = csv`) changes the retail or wholesale price of an existing product. Rows are written in the same transaction as the product update. Creates, and updates that don't change a price, write nothing. When a shared UPC moves from one item to another, the change is recorded under the new item id, because the shelf price for that barcode changed. On a merge (the item's own row and the barcode's holder were different rows, and the holder is deleted), the barcode's change from the holder's price to the incoming price is recorded under the new barcode. If the incoming item's own price also changed, and the old price differs from the holder's, a second row records that change under the item's previous barcode. History is never pruned. Expect a few hundred bytes per change.
- `products.last_seen_at` (epoch ms) is set on every write from sync or CSV. It is also bumped, and nothing else is written, when a record is skipped as stale but its item already has a row, because the item is still being sent. Products present before 1.2 get the upgrade time, so the "not seen in N days" list stays empty for the first N days after upgrading. The sync is a delta (only changed items are sent), so "not seen in N days" lists unchanged items too. It is a prompt to run a compare, not proof that an item is gone.
- Each upsert batch runs in an `IMMEDIATE` transaction (write lock taken up front), so a sync and a CSV import or a backup overlapping don't fail with `SQLITE_BUSY` when a read turns into a write.

## Health endpoint

`GET /api/health` needs no login and returns only aggregate numbers:

```json
{"status":"ok","checks":{"db":"ok","lastSuccessfulSyncAgeMin":3,"errorRate1h":0,"errorRate24h":0.0042,"dbSizeBytes":551550976},"reasons":["2 unauthorized sync attempt(s) in the last hour"],"checkedAt":"2026-11-28T17:00:00.000Z","version":"1.3.0"}
```

`version` (from 1.3.0) is the running release; `scripts/auto-update.sh` checks it after switching releases.

| Status | When | HTTP |
|--------|------|------|
| `ok` | Database readable, recent successful sync, error rate normal. | 200 |
| `degraded` | No successful sync for more than `HEALTH_SYNC_STALE_MINUTES` (default 1440, one day), or none recorded at all; or the sync error rate over the last hour is above `HEALTH_ERROR_RATE_THRESHOLD` (default 0.2) with at least `HEALTH_ERROR_RATE_MIN_REQUESTS` (default 20) calls; or more than `HEALTH_UNAUTHORIZED_THRESHOLD` (default 100) unauthorized sync attempts in the last hour. `reasons` says which. | 200 |
| `down` | The database can't be opened or read. | 503 |

The error rate leaves out rejected source records (`outcome = rejected`, a NetSuite data problem shown on `/admin/sync-errors`) and unauthorized calls (401). Both are excluded from the error count and the total, so the rate measures the app failing to handle valid calls.

Unauthorized calls are reported separately: when there were any in the last hour, `reasons` lists the count even while the status is `ok`. The status degrades only above `HEALTH_UNAUTHORIZED_THRESHOLD`.

Freshness deliberately uses the last HTTP 200 sync call of any kind, even one whose records were all skipped as stale or unchanged. It proves Celigo is still calling with a valid key. A rotated key in Celigo stops all 200s, so it shows up as `degraded` once the freshness limit passes. Set `HEALTH_SYNC_STALE_MINUTES` longer than the quietest normal gap between syncs (overnight, weekends), or you'll get a nightly degraded/recovered pair of alerts.

The endpoint is not behind the admin login, so **keep it off the internet**: the example nginx site only proxies `/api/sync/products`. The alert script calls it on `127.0.0.1:3100`. Alerting and backups: [on-prem-deployment.md §9](on-prem-deployment.md#9-monitoring-alerts-and-backups).

## Retention

- Defaults: 30 days for `success`/`info` rows, 180 days for `error` rows.
- Set `NETSUITE_ACCOUNT_ID` to turn NetSuite item ids into links in the admin views (left as plain text when unset).
- Precedence: value saved on the Settings page > `ACTIVITY_RETENTION_SUCCESS_DAYS` / `ACTIVITY_RETENTION_ERROR_DAYS` env > default.
- Pruning runs after a new activity row is written, at most once an hour (every 30 s while a backlog remains), in batches of 1,000 rows with a ~200 ms time budget per run, so sync requests are never blocked for long.
- `api_activity_daily` keeps per-day/route/level counts forever (a few rows per day), so the dashboard chart keeps history after raw rows are pruned.
- The app never runs `VACUUM`. Freed pages are reused by new rows, so the file stops growing but does not shrink. To reclaim disk once after the first big prune, stop the service, back up the DB, then run `sqlite3 price-checker.db 'VACUUM;'` (needs free disk roughly equal to the DB size, and can take minutes).

## Upgrading an existing database

On first start, `src/lib/db.ts`:

1. Adds the nullable columns to `api_activity` and `products.created_at_ts` (metadata-only, instant).
2. Creates indexes `idx_api_activity_level_created`, `idx_api_activity_route_level_created`, and a partial `idx_api_activity_item_created`.
3. Backfills `api_activity_daily` from existing rows once (guarded by the `activityDailyBackfilledAt` app setting).

Measured on a 528 MB copy with 1.6 M rows: about 4 s on a laptop SSD. Expect longer on the VM; the first request after deploy waits for it. `next build` also loads the DB module, so point `SQLITE_PATH` at the real DB only where you intend the migration to run.

Stop the app during the build and the first start after an upgrade (see [on-prem-deployment.md](on-prem-deployment.md#6-nginx-and-systemd)). The database is opened with a 30 s `busy_timeout`, set before any migration runs, so parallel `next build` workers or a briefly overlapping writer wait for the lock instead of failing at once. An index build that holds the lock for longer than that still fails the other side with `SQLITE_BUSY`.

After the upgrade, the first prune will work through the backlog older than the retention window over a few hours (about 1.3 M rows took ~85 s of total prune time in testing, spread over ~300 short runs).

Existing products have `created_at_ts = NULL`, so "new products (7d)" counts only products first seen after the upgrade.

### Upgrading to 1.2

On first start, `src/lib/db.ts` also:

1. Adds `products.last_seen_at` (metadata-only) and backfills it once with the upgrade time (now). NetSuite's last-modified date isn't used, because items it still sends are often months old there and would all show as "not seen". That is a single UPDATE of every product (about 40k rows, well under a second). Later starts skip it via an indexed check.
2. Creates `idx_products_last_seen` and a partial `idx_products_nonpositive_price`. Both are small, built from the 40k-row products table.
3. Creates `product_price_history` and its three indexes (empty).
4. Creates the partial index `idx_api_activity_barcode_conflicts` (only rows with outcome `barcode_reassigned`, `merged` or `skipped_stale`). Building it scans `api_activity` once, which takes a few seconds on a large table; the index itself stays tiny.

No table is rewritten. Back up first anyway (`scripts/backup-db.sh`). Price history starts empty at the upgrade.
