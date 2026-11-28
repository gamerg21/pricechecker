# Admin observability

## Pages (all require admin login)

| Path | Purpose |
|------|---------|
| `/admin` | Sync health: 24h ok/error counts, error rate, last successful sync, product total, new products (7d), 14-day daily charts. |
| `/admin/activity` | Activity/audit log. Filters: level, route, status (`400` or `4xx`), UTC date range, free text (message, item id, SKU, barcode, request id). "Show" expands metadata, `detail_json`, and the stored payload. "Export CSV" downloads the filtered set (max 100,000 rows). |
| `/admin/sync-errors` | Rejected `/api/sync/products` calls grouped by NetSuite internal id (Celigo's traceKey): count, first/last seen, latest reason, NetSuite link, and whether the item is now in the catalog. |
| `/admin/settings` | Retention settings, row count, last prune, "Prune now". |
| `GET /api/admin/activity/export` | CSV export; same query parameters as `/admin/activity`. Returns 401 without a session. |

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

After the upgrade, the first prune will work through the backlog older than the retention window over a few hours (about 1.3 M rows took ~85 s of total prune time in testing, spread over ~300 short runs).

Existing products have `created_at_ts = NULL`, so "new products (7d)" counts only products first seen after the upgrade.
