import path from "node:path";
import fs from "node:fs";
import Database from "better-sqlite3";

const dataDir = path.join(process.cwd(), "data");
const dbPath = process.env.SQLITE_PATH || path.join(dataDir, "price-checker.db");

fs.mkdirSync(path.dirname(dbPath), { recursive: true });

const db = new Database(dbPath);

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
