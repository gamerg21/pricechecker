import db, { usDateToEpoch } from "@/lib/db";
import { ProductRecord } from "@/lib/mock-products";

type ProductRow = {
  id: string;
  barcode: string;
  sku: string;
  name: string;
  description: string;
  price: number;
  wholesale_price: number | null;
  currency: string;
  image_url: string;
  updated_at: string;
  updated_at_ts: number | null;
  last_seen_at?: number | null;
};

function rowToProduct(row: ProductRow): ProductRecord {
  return {
    id: row.id,
    barcode: row.barcode,
    sku: row.sku,
    name: row.name,
    description: row.description,
    price: Number(row.price),
    wholesalePrice: row.wholesale_price != null ? Number(row.wholesale_price) : null,
    currency: "USD",
    imageUrl: row.image_url,
    updatedAt: row.updated_at,
  };
}

const insertStmt = db.prepare(`
  INSERT INTO products (id, barcode, sku, name, description, price, wholesale_price, currency, image_url, updated_at, updated_at_ts, created_at_ts, last_seen_at)
  VALUES (@id, @barcode, @sku, @name, @description, @price, @wholesalePrice, @currency, @imageUrl, @updatedAt, @updatedAtTs, @createdAtTs, @lastSeenAt);
`);

const updateByIdStmt = db.prepare(`
  UPDATE products
  SET barcode = @barcode,
      sku = @sku,
      name = @name,
      description = @description,
      price = @price,
      wholesale_price = @wholesalePrice,
      currency = @currency,
      image_url = @imageUrl,
      -- An undated record keeps the stored source date (text and timestamp together),
      -- so the admin "Updated" column displays and sorts by the same value.
      updated_at = CASE
        WHEN @updatedAtTs IS NULL AND updated_at_ts IS NOT NULL THEN updated_at
        ELSE @updatedAt
      END,
      updated_at_ts = COALESCE(@updatedAtTs, updated_at_ts),
      last_seen_at = @lastSeenAt
  WHERE id = @id;
`);

const updateByBarcodeStmt = db.prepare(`
  UPDATE products
  SET id = @id,
      sku = @sku,
      name = @name,
      description = @description,
      price = @price,
      wholesale_price = @wholesalePrice,
      currency = @currency,
      image_url = @imageUrl,
      -- An undated record keeps the stored source date (text and timestamp together),
      -- so the admin "Updated" column displays and sorts by the same value.
      updated_at = CASE
        WHEN @updatedAtTs IS NULL AND updated_at_ts IS NOT NULL THEN updated_at
        ELSE @updatedAt
      END,
      updated_at_ts = COALESCE(@updatedAtTs, updated_at_ts),
      last_seen_at = @lastSeenAt
  WHERE barcode = @barcode;
`);

const deleteByBarcodeStmt = db.prepare("DELETE FROM products WHERE barcode = ?");

/** A stale record still proves its item is being sent; bump only last_seen_at. */
const touchLastSeenStmt = db.prepare("UPDATE products SET last_seen_at = @lastSeenAt WHERE id = @id");

const insertPriceHistoryStmt = db.prepare(`
  INSERT INTO product_price_history
    (product_id, barcode, old_price, new_price, old_wholesale, new_wholesale, source, changed_at)
  VALUES (@productId, @barcode, @oldPrice, @newPrice, @oldWholesale, @newWholesale, @source, @changedAt)
`);

/** Where an upsert came from; recorded on price-history rows. */
export type UpsertSource = "sync" | "csv";

/** Prices are compared at 1/10,000 of a unit so float noise never logs a change. */
function samePrice(a: number | null | undefined, b: number | null | undefined): boolean {
  if (a == null || b == null) return a == null && b == null;
  return Math.round(Number(a) * 10_000) === Math.round(Number(b) * 10_000);
}

const countStmt = db.prepare("SELECT COUNT(*) AS total FROM products");
const findByBarcodeStmt = db.prepare(
  "SELECT * FROM products WHERE barcode = ? LIMIT 1",
);
const findByIdStmt = db.prepare(
  "SELECT * FROM products WHERE id = ? LIMIT 1",
);
const listRecentStmt = db.prepare(
  "SELECT * FROM products ORDER BY updated_at DESC, name ASC, id ASC LIMIT ?",
);

const countSearchStmt = db.prepare(`
  SELECT COUNT(*) AS total FROM products
  WHERE barcode LIKE @pat ESCAPE '\\'
     OR sku LIKE @pat ESCAPE '\\'
     OR name LIKE @pat ESCAPE '\\'
`);

export type ProductSortKey =
  | "barcode"
  | "sku"
  | "name"
  | "price"
  | "wholesale"
  | "updatedAt";

export type SortDirection = "asc" | "desc";

/** Whitelist mapping API sort keys -> physical columns (prevents SQL injection). */
const SORT_COLUMNS: Record<ProductSortKey, string> = {
  barcode: "barcode",
  sku: "sku",
  name: "name",
  price: "price",
  wholesale: "wholesale_price",
  // updated_at is a US-format string; sort on the parsed epoch column instead.
  updatedAt: "updated_at_ts",
};

/** Text columns sort case-insensitively (a-z feels natural regardless of case). */
const TEXT_SORT_KEYS = new Set<ProductSortKey>(["barcode", "sku", "name"]);

/** Nullable columns push NULLs to the bottom regardless of direction. */
const NULLABLE_SORT_KEYS = new Set<ProductSortKey>(["wholesale", "updatedAt"]);

export function isProductSortKey(v: string): v is ProductSortKey {
  return Object.prototype.hasOwnProperty.call(SORT_COLUMNS, v);
}

/**
 * Build a safe ORDER BY clause for the given sort key + direction.
 * Column identifiers come from the SORT_COLUMNS whitelist, never user input.
 * - text columns use COLLATE NOCASE
 * - wholesale_price (nullable) always sorts NULLs last
 * - id ASC is appended as a stable tiebreaker for deterministic paging
 */
function buildOrderBy(sortKey: ProductSortKey, sortDir: SortDirection): string {
  const col = SORT_COLUMNS[sortKey];
  const dir = sortDir === "asc" ? "ASC" : "DESC";
  const collate = TEXT_SORT_KEYS.has(sortKey) ? " COLLATE NOCASE" : "";
  const nullsLast = NULLABLE_SORT_KEYS.has(sortKey)
    ? `(${col} IS NULL) ASC, `
    : "";
  return `ORDER BY ${nullsLast}${col}${collate} ${dir}, id ASC`;
}

function escapeLikePattern(raw: string): string {
  return raw.replace(/\\/g, "\\\\").replace(/%/g, "\\%").replace(/_/g, "\\_");
}

function normalizeSearchQuery(q: string): string | null {
  const t = q.trim();
  return t.length > 0 ? t : null;
}

export function findProductByBarcode(barcode: string): ProductRecord | null {
  const row = findByBarcodeStmt.get(barcode) as ProductRow | undefined;
  return row ? rowToProduct(row) : null;
}

export type UpsertOutcome =
  | "created"
  | "updated"
  | "merged"
  /** The barcode belonged to a different item id; that row now holds the incoming item. */
  | "barcode_reassigned"
  /** Incoming record was older than the stored one it conflicted with; nothing written. */
  | "skipped_stale";

export type UpsertResult = {
  /** Number of records written (excludes skipped_stale). */
  total: number;
  created: number;
  updated: number;
  /** id and barcode matched two different existing rows; one was folded into the other. */
  merged: number;
  barcode_reassigned: number;
  skipped_stale: number;
  /** Writes that changed the retail or wholesale price of an existing row (price history rows). */
  price_changes: number;
  /** Per-record outcome, in input order. `displacedId` is the item id that lost the barcode. */
  outcomes: { id: string; barcode: string; outcome: UpsertOutcome; displacedId?: string }[];
};

/**
 * Upsert products and report which were new vs updated.
 * Every write sets last_seen_at. When an existing row's retail or wholesale price
 * changes, a product_price_history row is written in the same transaction.
 */
export function upsertProductsDetailed(
  products: ProductRecord[],
  options: { source?: UpsertSource } = {},
): UpsertResult {
  const source: UpsertSource = options.source ?? "sync";
  const result: UpsertResult = {
    total: 0,
    created: 0,
    updated: 0,
    merged: 0,
    barcode_reassigned: 0,
    skipped_stale: 0,
    price_changes: 0,
    outcomes: [],
  };
  const record = (product: ProductRecord, outcome: UpsertOutcome, displacedId?: string) => {
    result[outcome] += 1;
    result.outcomes.push({
      id: product.id,
      barcode: product.barcode,
      outcome,
      ...(displacedId ? { displacedId } : {}),
    });
  };
  const now = Date.now();
  /**
   * History row when `previous` (the row being overwritten) had different prices.
   * `barcode` defaults to the incoming barcode; the merge path passes the item's old one.
   */
  const recordPriceChange = (
    previous: ProductRow,
    product: ProductRecord,
    barcode: string = product.barcode,
  ) => {
    const newWholesale = product.wholesalePrice ?? null;
    if (samePrice(previous.price, product.price) && samePrice(previous.wholesale_price, newWholesale)) {
      return;
    }
    insertPriceHistoryStmt.run({
      productId: product.id,
      barcode,
      oldPrice: previous.price,
      newPrice: product.price,
      oldWholesale: previous.wholesale_price,
      newWholesale,
      source,
      changedAt: now,
    });
    result.price_changes += 1;
  };

  const transaction = db.transaction((records: ProductRecord[]) => {
    for (const product of records) {
      // Augment with the sortable epoch derived from the US-format updatedAt.
      const row = {
        ...product,
        // Undated records store no timestamp, so they rank oldest in later conflicts
        // instead of looking newest because of their import time.
        updatedAtTs: product.updatedAtFromSource === false ? null : usDateToEpoch(product.updatedAt),
        createdAtTs: now,
        lastSeenAt: now,
      };
      const existingById = findByIdStmt.get(product.id) as ProductRow | undefined;
      const incomingUndated = product.updatedAtFromSource === false || row.updatedAtTs == null;
      const existingByBarcode = findByBarcodeStmt.get(product.barcode) as ProductRow | undefined;

      if (existingById && existingByBarcode && existingById.id !== existingByBarcode.id) {
        // The barcode belongs to another item. The incoming record wins only when it is
        // at least as new as BOTH stored rows it would overwrite (its own row and the
        // barcode holder). Compare parsed timestamps, not raw US-format strings.
        // Unparseable timestamps count as oldest, and a record with no source
        // last-modified date can't prove it's newer, so it never displaces another item.
        const incomingTs = row.updatedAtTs ?? -Infinity;
        const newestStoredTs = Math.max(
          existingByBarcode.updated_at_ts ?? -Infinity,
          existingById.updated_at_ts ?? -Infinity,
        );
        if (incomingUndated || incomingTs < newestStoredTs) {
          // Nothing else is written, but the item is still being sent.
          touchLastSeenStmt.run({ id: existingById.id, lastSeenAt: now });
          record(product, "skipped_stale", existingByBarcode.id);
          continue;
        }
        deleteByBarcodeStmt.run(product.barcode);
        updateByIdStmt.run(row);
        // The barcode's shelf price moves from the deleted holder's price to the incoming one.
        recordPriceChange(existingByBarcode, product);
        // The incoming item's own price change, logged against its previous barcode,
        // unless it is the same old -> new transition already recorded above.
        const sameTransition =
          existingById.barcode === existingByBarcode.barcode &&
          samePrice(existingById.price, existingByBarcode.price) &&
          samePrice(existingById.wholesale_price, existingByBarcode.wholesale_price);
        if (!sameTransition) recordPriceChange(existingById, product, existingById.barcode);
        record(product, "merged", existingByBarcode.id);
        continue;
      }

      if (existingById) {
        updateByIdStmt.run(row);
        recordPriceChange(existingById, product);
        record(product, "updated");
        continue;
      }

      if (existingByBarcode) {
        // A different item id already owns this barcode (shared UPC in NetSuite).
        // Only take it over with data at least as new, so two items sharing a UPC
        // don't overwrite each other with stale data on alternating syncs.
        const incomingTs = row.updatedAtTs ?? -Infinity;
        if (incomingUndated || incomingTs < (existingByBarcode.updated_at_ts ?? -Infinity)) {
          record(product, "skipped_stale", existingByBarcode.id);
          continue;
        }
        updateByBarcodeStmt.run(row);
        // The shelf price for this barcode changes too, so history keeps it (keyed by the new id).
        recordPriceChange(existingByBarcode, product);
        record(product, "barcode_reassigned", existingByBarcode.id);
        continue;
      }

      insertStmt.run(row);
      record(product, "created");
    }
  });
  // IMMEDIATE takes the write lock up front: a deferred transaction that reads first
  // and then writes can fail with SQLITE_BUSY when another process is writing.
  transaction.immediate(products);
  // Records written; skipped_stale records changed nothing.
  result.total = products.length - result.skipped_stale;
  return result;
}

export function upsertProducts(products: ProductRecord[], options: { source?: UpsertSource } = {}) {
  return upsertProductsDetailed(products, options).total;
}

const countCreatedSinceStmt = db.prepare(
  "SELECT COUNT(*) AS total FROM products WHERE created_at_ts >= ?",
);

/** Products first inserted at or after `sinceMs` (rows predating created_at_ts are excluded). */
export function countProductsCreatedSince(sinceMs: number): number {
  return (countCreatedSinceStmt.get(sinceMs) as { total: number }).total;
}

export function countProductsCreatedInLastDays(days: number): number {
  return countProductsCreatedSince(Date.now() - days * 24 * 60 * 60 * 1000);
}

export function getProductCount() {
  return (countStmt.get() as { total: number }).total;
}

const PAGE_LIMIT_MAX = 250;

export function listProductsPage(options: {
  limit: number;
  offset?: number;
  q?: string | null;
  sortKey?: ProductSortKey;
  sortDir?: SortDirection;
}): {
  products: ProductRecord[];
  totalMatched: number;
  hasMore: boolean;
} {
  const safeLimit = Math.max(1, Math.min(Math.floor(options.limit), PAGE_LIMIT_MAX));
  const safeOffset = Math.max(0, Math.floor(options.offset ?? 0));
  const search = normalizeSearchQuery(options.q ?? "");
  const sortKey = options.sortKey ?? "updatedAt";
  const sortDir = options.sortDir ?? "desc";
  const orderBy = buildOrderBy(sortKey, sortDir);

  const totalMatched = search
    ? (countSearchStmt.get({ pat: `%${escapeLikePattern(search)}%` }) as {
        total: number;
      }).total
    : getProductCount();

  // Column identifiers in orderBy come from a whitelist; limit/offset/pat are bound.
  const whereClause = search
    ? `WHERE barcode LIKE @pat ESCAPE '\\'
         OR sku LIKE @pat ESCAPE '\\'
         OR name LIKE @pat ESCAPE '\\'`
    : "";
  const sql = `SELECT * FROM products ${whereClause} ${orderBy} LIMIT @limit OFFSET @offset`;
  const params: Record<string, unknown> = {
    limit: safeLimit,
    offset: safeOffset,
  };
  if (search) params.pat = `%${escapeLikePattern(search)}%`;

  const rows = db.prepare(sql).all(params) as ProductRow[];
  const products = rows.map(rowToProduct);
  const hasMore = safeOffset + products.length < totalMatched;

  return { products, totalMatched, hasMore };
}

export function listProducts(limit = 100): ProductRecord[] {
  const safeLimit = Math.max(1, Math.min(limit, 500));
  return (listRecentStmt.all(safeLimit) as ProductRow[]).map(rowToProduct);
}
