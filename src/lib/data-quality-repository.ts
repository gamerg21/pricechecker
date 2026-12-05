/**
 * Read-only queries behind /admin/data-quality. Every list is capped or paginated.
 */
import { adminAuditRetentionDays } from "@/lib/api-activity-repository";
import db from "@/lib/db";

const DAY_MS = 24 * 60 * 60 * 1000;

function clampLimit(limit: number, max = 200): number {
  return Math.max(1, Math.min(Math.floor(limit) || 1, max));
}

// --- Barcode conflicts (from the activity log) ---------------------------------

export type ConflictWindows = {
  /** Window for /api/sync/products rows (single-record and batch): capped at the success/info retention. */
  syncDays: number;
  /** Window for /api/admin/upload-csv rows: capped at the admin audit retention (at least 365 days). */
  csvDays: number;
};

/**
 * The conflict window per source. Sync rows have no actor, so rows older than the
 * success/info retention are pruned and a longer window would only scan for rows that
 * are gone. CSV-import rows carry the admin actor and are kept at least
 * ADMIN_AUDIT_MIN_RETENTION_DAYS, so they keep the requested window up to that.
 */
export function conflictWindowDays(
  requestedDays: number,
  retention: { successDays: number; errorDays: number },
): ConflictWindows {
  const clamp = (cap: number) => Math.max(1, Math.min(requestedDays, cap));
  return { syncDays: clamp(retention.successDays), csvDays: clamp(adminAuditRetentionDays(retention)) };
}

export type BarcodeConflictGroup = {
  barcode: string;
  count: number;
  firstSeen: string;
  lastSeen: string;
  /** Incoming item ids and displaced item ids seen for this barcode. */
  itemIds: string[];
  reassigned: number;
  merged: number;
  skippedStale: number;
  /** Item that holds the barcode in the catalog now (null when none does). */
  holderId: string | null;
  holderName: string | null;
};

/**
 * Barcode conflicts in the windows, grouped by barcode, from two sources:
 * - single-record sync rows with outcome barcode_reassigned / merged / skipped_stale.
 *   That WHERE clause repeats idx_api_activity_barcode_conflicts' predicate exactly
 *   so SQLite uses that small partial index;
 * - the `barcodeConflicts` list in the detail of successful batch syncs and CSV
 *   imports, expanded with json_each. These rows are found through
 *   idx_api_activity_route_level_created. Each batch row stores only the first few
 *   conflicts (25 per sync call, 100 per CSV import).
 * Single-record rows and batch sync rows use `syncSinceIso`; CSV-import rows use
 * `csvSinceIso` (see conflictWindowDays). With equal bounds this is one window.
 */
export function listBarcodeConflicts(options: {
  syncSinceIso: string;
  csvSinceIso: string;
  q?: string | null;
  limit: number;
  offset: number;
}): { groups: BarcodeConflictGroup[]; total: number } {
  const params = {
    syncSince: options.syncSinceIso,
    csvSince: options.csvSinceIso,
    // The earlier of the two (ISO strings compare in time order): the index range bound
    // for the batch scan; the per-route bound below narrows sync rows to their window.
    batchSince: options.csvSinceIso < options.syncSinceIso ? options.csvSinceIso : options.syncSinceIso,
    q: options.q?.trim() || null,
    limit: clampLimit(options.limit),
    offset: Math.max(0, Math.floor(options.offset)),
  };
  const base = `
    WITH single AS (
      SELECT barcode, item_id, outcome, created_at,
        CASE WHEN json_valid(detail_json) THEN json_extract(detail_json, '$.displacedId') END AS displaced
      FROM api_activity
      WHERE outcome IN ('barcode_reassigned', 'merged', 'skipped_stale')
        AND created_at >= @syncSince AND barcode IS NOT NULL
    ),
    batch AS (
      -- Only object entries: json_extract on a non-JSON scalar would raise and
      -- break the whole page.
      SELECT CAST(CASE WHEN j.type = 'object' THEN json_extract(j.value, '$.barcode') END AS TEXT) AS barcode,
        CAST(CASE WHEN j.type = 'object' THEN json_extract(j.value, '$.id') END AS TEXT) AS item_id,
        CASE WHEN j.type = 'object' THEN json_extract(j.value, '$.outcome') END AS outcome,
        a.created_at,
        CAST(CASE WHEN j.type = 'object' THEN json_extract(j.value, '$.displacedId') END AS TEXT) AS displaced
      FROM api_activity a,
        -- Invalid JSON becomes '{}' so json_each yields nothing instead of failing.
        json_each(CASE WHEN json_valid(a.detail_json) THEN a.detail_json ELSE '{}' END, '$.barcodeConflicts') j
      WHERE a.route IN ('/api/sync/products', '/api/admin/upload-csv') AND a.level = 'success'
        AND a.created_at >= @batchSince
        AND (a.route = '/api/admin/upload-csv' OR a.created_at >= @syncSince)
        AND (a.route = '/api/sync/products' OR a.created_at >= @csvSince)
        AND a.detail_json LIKE '%"barcodeConflicts"%'
        AND j.type = 'object'
    ),
    c AS (
      SELECT * FROM single
      UNION ALL
      SELECT * FROM batch
      WHERE barcode IS NOT NULL AND outcome IN ('barcode_reassigned', 'merged', 'skipped_stale')
    ),
    grouped AS (
      SELECT barcode, COUNT(*) AS cnt, MIN(created_at) AS first_seen, MAX(created_at) AS last_seen,
        group_concat(DISTINCT item_id) AS ids, group_concat(DISTINCT displaced) AS displaced_ids,
        SUM(outcome = 'barcode_reassigned') AS reassigned,
        SUM(outcome = 'merged') AS merged,
        SUM(outcome = 'skipped_stale') AS skipped_stale
      FROM c
      WHERE @q IS NULL OR barcode = @q OR item_id = @q OR displaced = @q
      GROUP BY barcode
    )`;
  // One pass: the total rides along on every row (COUNT(*) OVER () is computed over all
  // groups before LIMIT/OFFSET), so the CTE and its json_each run once per page view.
  // products.barcode is UNIQUE, so the join can't multiply groups.
  const rows = db
    .prepare(
      `${base}
      SELECT g.*, p.id AS holder_id, p.name AS holder_name, COUNT(*) OVER () AS total_count
      FROM grouped g LEFT JOIN products p ON p.barcode = g.barcode
      ORDER BY g.last_seen DESC, g.barcode
      LIMIT @limit OFFSET @offset`,
    )
    .all(params) as {
    barcode: string;
    cnt: number;
    first_seen: string;
    last_seen: string;
    ids: string | null;
    displaced_ids: string | null;
    reassigned: number;
    merged: number;
    skipped_stale: number;
    holder_id: string | null;
    holder_name: string | null;
    total_count: number;
  }[];
  // A page past the end has no row to carry the total; count separately only then.
  const total =
    rows.length > 0
      ? rows[0].total_count
      : params.offset > 0
        ? (db.prepare(`${base} SELECT COUNT(*) AS n FROM grouped`).get(params) as { n: number }).n
        : 0;

  return {
    total,
    groups: rows.map((r) => {
      const ids = new Set(
        [r.ids, r.displaced_ids]
          .filter((v): v is string => Boolean(v))
          .flatMap((v) => v.split(","))
          .map((v) => v.trim())
          .filter(Boolean),
      );
      return {
        barcode: r.barcode,
        count: r.cnt,
        firstSeen: r.first_seen,
        lastSeen: r.last_seen,
        itemIds: [...ids].sort((a, b) => a.localeCompare(b, "en", { numeric: true })),
        reassigned: r.reassigned,
        merged: r.merged,
        skippedStale: r.skipped_stale,
        holderId: r.holder_id,
        holderName: r.holder_name,
      };
    }),
  };
}

// --- Product lists -------------------------------------------------------------

export type QualityProduct = {
  id: string;
  barcode: string;
  sku: string;
  name: string;
  price: number;
  wholesalePrice: number | null;
  lastSeenAt: number | null;
  updatedAt: string;
};

type QualityRow = {
  id: string;
  barcode: string;
  sku: string;
  name: string;
  price: number;
  wholesale_price: number | null;
  last_seen_at: number | null;
  updated_at: string;
};

const QUALITY_COLUMNS = "id, barcode, sku, name, price, wholesale_price, last_seen_at, updated_at";

function toQualityProduct(r: QualityRow): QualityProduct {
  return {
    id: r.id,
    barcode: r.barcode,
    sku: r.sku,
    name: r.name,
    price: Number(r.price),
    wholesalePrice: r.wholesale_price != null ? Number(r.wholesale_price) : null,
    lastSeenAt: r.last_seen_at,
    updatedAt: r.updated_at,
  };
}

/** Products priced at or below zero (explicit $0 items and bad data). */
export function listNonPositivePriceProducts(limit: number): { rows: QualityProduct[]; total: number } {
  const total = (
    db.prepare(`SELECT COUNT(*) AS n FROM products WHERE price <= 0`).get() as { n: number }
  ).n;
  const rows = db
    .prepare(
      `SELECT ${QUALITY_COLUMNS} FROM products WHERE price <= 0
       ORDER BY name COLLATE NOCASE, id LIMIT ?`,
    )
    .all(clampLimit(limit)) as QualityRow[];
  return { rows: rows.map(toQualityProduct), total };
}

/** Products no sync or CSV import has written in the last `days` days (oldest first). */
export function listProductsNotSeenSince(
  days: number,
  limit: number,
): { rows: QualityProduct[]; total: number; cutoffMs: number } {
  const cutoffMs = Date.now() - days * DAY_MS;
  const total = (
    db.prepare(`SELECT COUNT(*) AS n FROM products WHERE last_seen_at < ?`).get(cutoffMs) as { n: number }
  ).n;
  const rows = db
    .prepare(
      `SELECT ${QUALITY_COLUMNS} FROM products WHERE last_seen_at < ?
       ORDER BY last_seen_at ASC, id LIMIT ?`,
    )
    .all(cutoffMs, clampLimit(limit)) as QualityRow[];
  return { rows: rows.map(toQualityProduct), total, cutoffMs };
}

// --- Price history ---------------------------------------------------------------

export type PriceChange = {
  id: number;
  productId: string;
  barcode: string;
  name: string | null;
  oldPrice: number | null;
  newPrice: number | null;
  oldWholesale: number | null;
  newWholesale: number | null;
  source: "sync" | "csv";
  changedAt: number;
};

/** Newest first; `q` filters by exact NetSuite id or barcode. */
export function listPriceHistory(options: {
  q?: string | null;
  limit: number;
  offset: number;
}): { rows: PriceChange[]; total: number } {
  const q = options.q?.trim() || null;
  const where = q ? `WHERE h.product_id = @q OR h.barcode = @q` : "";
  const params = {
    q,
    limit: clampLimit(options.limit),
    offset: Math.max(0, Math.floor(options.offset)),
  };
  const total = (
    db.prepare(`SELECT COUNT(*) AS n FROM product_price_history h ${where}`).get(params) as { n: number }
  ).n;
  const rows = db
    .prepare(
      `SELECT h.id, h.product_id, h.barcode, h.old_price, h.new_price, h.old_wholesale,
         h.new_wholesale, h.source, h.changed_at, p.name
       FROM product_price_history h
       LEFT JOIN products p ON p.id = h.product_id
       ${where}
       ORDER BY h.changed_at DESC, h.id DESC
       LIMIT @limit OFFSET @offset`,
    )
    .all(params) as {
    id: number;
    product_id: string;
    barcode: string;
    old_price: number | null;
    new_price: number | null;
    old_wholesale: number | null;
    new_wholesale: number | null;
    source: "sync" | "csv";
    changed_at: number;
    name: string | null;
  }[];
  return {
    total,
    rows: rows.map((r) => ({
      id: r.id,
      productId: r.product_id,
      barcode: r.barcode,
      name: r.name,
      oldPrice: r.old_price,
      newPrice: r.new_price,
      oldWholesale: r.old_wholesale,
      newWholesale: r.new_wholesale,
      source: r.source,
      changedAt: r.changed_at,
    })),
  };
}

export function countPriceChangesSince(days: number): number {
  return (
    db
      .prepare(`SELECT COUNT(*) AS n FROM product_price_history WHERE changed_at >= ?`)
      .get(Date.now() - days * DAY_MS) as { n: number }
  ).n;
}
