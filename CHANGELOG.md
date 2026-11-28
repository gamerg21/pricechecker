# Changelog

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
- Admin sessions are re-checked against the users table, so a removed admin is signed out on their next request instead of when their session token expires.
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
