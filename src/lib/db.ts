import path from "node:path";
import fs from "node:fs";
import Database from "better-sqlite3";

const dataDir = path.join(process.cwd(), "data");
const dbPath = process.env.SQLITE_PATH || path.join(dataDir, "price-checker.db");

fs.mkdirSync(path.dirname(dbPath), { recursive: true });

const db = new Database(dbPath);

// Wait up to 30 s for a lock (better-sqlite3's default is 5 s). Set before any
// migration: the startup migrations below can build indexes over api_activity, and
// parallel `next build` workers or a running app writing at the same time would
// otherwise hit SQLITE_BUSY while this module initializes.
db.pragma("busy_timeout = 30000");

db.pragma("journal_mode = WAL");
db.pragma("foreign_keys = ON");

db.exec(`
  CREATE TABLE IF NOT EXISTS products (
    id TEXT PRIMARY KEY,
    barcode TEXT NOT NULL UNIQUE,
    sku TEXT NOT NULL,
    name TEXT NOT NULL,
    description TEXT NOT NULL,
    price REAL NOT NULL,
    wholesale_price REAL,
    currency TEXT NOT NULL,
    image_url TEXT NOT NULL,
    updated_at TEXT NOT NULL,
    updated_at_ts INTEGER
  );
`);

// Migration: add wholesale_price to existing databases
try {
  db.exec(`ALTER TABLE products ADD COLUMN wholesale_price REAL`);
} catch {
  // Column already exists — safe to ignore
}

// Migration: add a sortable epoch-ms column for updated_at.
// updated_at is stored as a US-format string (e.g. "9/9/2025 3:53 pm"),
// which sorts incorrectly as text. updated_at_ts holds the parsed epoch
// so date sorting is chronologically correct.
try {
  db.exec(`ALTER TABLE products ADD COLUMN updated_at_ts INTEGER`);
} catch {
  // Column already exists — safe to ignore
}

/**
 * Parse a US-format datetime string (e.g. "9/9/2025 3:53 pm") to epoch ms.
 * Returns null if unparseable. Used for the sortable updated_at_ts column.
 */
export function usDateToEpoch(value: string | null | undefined): number | null {
  if (!value) return null;
  const t = new Date(value).getTime();
  return Number.isNaN(t) ? null : t;
}

// One-time backfill of updated_at_ts for rows imported before this column existed.
// Guarded by a flag: rows synced later without a source Last Modified date keep a
// NULL timestamp on purpose (they rank oldest), and must not be re-stamped from
// their text updated_at (the import time) on every restart.
{
  // app_settings is created again (idempotently) further down with the other tables.
  db.exec(`CREATE TABLE IF NOT EXISTS app_settings (key TEXT PRIMARY KEY, value TEXT NOT NULL);`);
  const flagKey = "productsUpdatedTsBackfilledAt";
  const getFlag = db.prepare(`SELECT 1 FROM app_settings WHERE key = ?`);
  // Cheap read-only check first so normal starts never take the write lock.
  if (!getFlag.get(flagKey)) {
    // Check, backfill and set the flag in one IMMEDIATE transaction, so a second
    // process starting at the same time can't import an undated row between our
    // flag check and our scan (and get it re-stamped with its import time).
    const select = db.prepare(`SELECT id, updated_at FROM products WHERE updated_at_ts IS NULL`);
    const upd = db.prepare(`UPDATE products SET updated_at_ts = @ts WHERE id = @id`);
    const setFlag = db.prepare(`INSERT OR IGNORE INTO app_settings (key, value) VALUES (?, ?)`);
    db.transaction(() => {
      if (getFlag.get(flagKey)) return;
      const rows = select.all() as { id: string; updated_at: string }[];
      for (const r of rows) upd.run({ id: r.id, ts: usDateToEpoch(r.updated_at) });
      setFlag.run(flagKey, new Date().toISOString());
    }).immediate();
  }
}

db.exec(`
  CREATE INDEX IF NOT EXISTS idx_products_barcode
  ON products(barcode);
`);

db.exec(`
  CREATE INDEX IF NOT EXISTS idx_products_updated_ts
  ON products(updated_at_ts DESC, id ASC);
`);

db.exec(`
  CREATE TABLE IF NOT EXISTS api_activity (
    id TEXT PRIMARY KEY,
    created_at TEXT NOT NULL,
    route TEXT NOT NULL,
    method TEXT NOT NULL,
    status INTEGER NOT NULL,
    level TEXT NOT NULL,
    message TEXT NOT NULL,
    detail_json TEXT
  );
`);

db.exec(`
  CREATE INDEX IF NOT EXISTS idx_api_activity_created_at
  ON api_activity(created_at DESC);
`);

db.exec(`
  CREATE TABLE IF NOT EXISTS users (
    id TEXT PRIMARY KEY,
    username TEXT NOT NULL UNIQUE,
    password_hash TEXT NOT NULL,
    created_at TEXT NOT NULL
  );
`);

db.exec(`
  CREATE TABLE IF NOT EXISTS app_settings (
    key TEXT PRIMARY KEY,
    value TEXT NOT NULL
  );
`);

/** Add a column only if it is missing (idempotent; ALTER TABLE ADD COLUMN is metadata-only in SQLite). */
function addColumnIfMissing(table: string, column: string, type: string) {
  const cols = db.prepare(`PRAGMA table_info(${table})`).all() as { name: string }[];
  if (cols.some((c) => c.name === column)) return;
  try {
    db.exec(`ALTER TABLE ${table} ADD COLUMN ${column} ${type}`);
  } catch (err) {
    // Another process (e.g. a parallel build worker) may have added it first.
    if (!(err instanceof Error && /duplicate column/i.test(err.message))) throw err;
  }
}

// Migration: first-seen timestamp so "new products" can be distinguished from updates.
// Rows that existed before this column was added stay NULL (unknown creation time).
addColumnIfMissing("products", "created_at_ts", "INTEGER");
db.exec(`
  CREATE INDEX IF NOT EXISTS idx_products_created_ts
  ON products(created_at_ts) WHERE created_at_ts IS NOT NULL;
`);

// Migration (1.2): last time a sync or CSV import sent this product (epoch ms).
// Existing rows are backfilled once with the migration time (now). updated_at_ts is
// not used: NetSuite's last-modified date is often months old for items it still
// sends, so they would all look "not seen" right after deploy. The UPDATE touches
// only NULL rows, so it is a no-op after the first start.
addColumnIfMissing("products", "last_seen_at", "INTEGER");
db.exec(`
  CREATE INDEX IF NOT EXISTS idx_products_last_seen
  ON products(last_seen_at);
`);
// Read-only check first (uses the index) so normal starts never take the write lock.
if (db.prepare(`SELECT 1 FROM products WHERE last_seen_at IS NULL LIMIT 1`).get()) {
  db.prepare(
    `UPDATE products SET last_seen_at = @now WHERE last_seen_at IS NULL`,
  ).run({ now: Date.now() });
}
// Small partial index for the data-quality "price <= 0" list.
db.exec(`
  CREATE INDEX IF NOT EXISTS idx_products_nonpositive_price
  ON products(price) WHERE price <= 0;
`);

// Price history (1.2): one row per retail/wholesale change on an existing product.
// Never pruned. No foreign key so history survives merges and removals.
db.exec(`
  CREATE TABLE IF NOT EXISTS product_price_history (
    id INTEGER PRIMARY KEY AUTOINCREMENT,
    product_id TEXT NOT NULL,
    barcode TEXT NOT NULL,
    old_price REAL,
    new_price REAL,
    old_wholesale REAL,
    new_wholesale REAL,
    source TEXT NOT NULL CHECK (source IN ('sync', 'csv')),
    changed_at INTEGER NOT NULL
  );
`);
db.exec(`
  CREATE INDEX IF NOT EXISTS idx_price_history_changed
  ON product_price_history(changed_at DESC);
`);
db.exec(`
  CREATE INDEX IF NOT EXISTS idx_price_history_product
  ON product_price_history(product_id, changed_at DESC);
`);
db.exec(`
  CREATE INDEX IF NOT EXISTS idx_price_history_barcode
  ON product_price_history(barcode, changed_at DESC);
`);

// Migration: structured observability columns on api_activity.
// All nullable so existing rows are untouched; no table rewrite.
addColumnIfMissing("api_activity", "request_id", "TEXT");
addColumnIfMissing("api_activity", "duration_ms", "INTEGER");
addColumnIfMissing("api_activity", "client_ip", "TEXT");
addColumnIfMissing("api_activity", "actor", "TEXT");
addColumnIfMissing("api_activity", "outcome", "TEXT");
addColumnIfMissing("api_activity", "item_id", "TEXT");
addColumnIfMissing("api_activity", "barcode", "TEXT");
addColumnIfMissing("api_activity", "sku", "TEXT");
addColumnIfMissing("api_activity", "reason", "TEXT");
addColumnIfMissing("api_activity", "payload_json", "TEXT");

// Filter indexes. On a large existing table each CREATE INDEX is a one-time scan.
db.exec(`
  CREATE INDEX IF NOT EXISTS idx_api_activity_level_created
  ON api_activity(level, created_at);
`);
db.exec(`
  CREATE INDEX IF NOT EXISTS idx_api_activity_route_level_created
  ON api_activity(route, level, created_at);
`);
// Partial index: legacy rows have NULL item_id, so this stays small.
db.exec(`
  CREATE INDEX IF NOT EXISTS idx_api_activity_item_created
  ON api_activity(item_id, created_at) WHERE item_id IS NOT NULL;
`);

// Partial index (1.2) for the data-quality barcode-conflict view. Only single-record
// sync rows with these outcomes are indexed, so it stays tiny. The query must repeat
// this WHERE clause exactly for SQLite to use it.
db.exec(`
  CREATE INDEX IF NOT EXISTS idx_api_activity_barcode_conflicts
  ON api_activity(created_at, barcode)
  WHERE outcome IN ('barcode_reassigned', 'merged', 'skipped_stale');
`);

// Daily rollup so history survives retention pruning of raw rows.
db.exec(`
  CREATE TABLE IF NOT EXISTS api_activity_daily (
    day TEXT NOT NULL,
    route TEXT NOT NULL,
    level TEXT NOT NULL,
    count INTEGER NOT NULL DEFAULT 0,
    total_duration_ms INTEGER NOT NULL DEFAULT 0,
    PRIMARY KEY (day, route, level)
  );
`);

// One-time backfill of the daily rollup from existing raw rows (guarded by a flag
// so it only scans api_activity once, in the same transaction that sets the flag).
{
  const flagKey = "activityDailyBackfilledAt";
  const getFlag = db.prepare(`SELECT 1 FROM app_settings WHERE key = ?`);
  if (!getFlag.get(flagKey)) {
    // IMMEDIATE takes the write lock up front; re-check the flag inside it so two
    // processes starting together never double-count.
    db.transaction(() => {
      if (getFlag.get(flagKey)) return;
      db.exec(`
        INSERT INTO api_activity_daily (day, route, level, count, total_duration_ms)
        SELECT substr(created_at, 1, 10), route, level, COUNT(*), COALESCE(SUM(duration_ms), 0)
        FROM api_activity
        GROUP BY substr(created_at, 1, 10), route, level
      `);
      db.prepare(`INSERT INTO app_settings (key, value) VALUES (?, ?)`).run(
        flagKey,
        new Date().toISOString(),
      );
    }).immediate();
  }
}

export default db;
