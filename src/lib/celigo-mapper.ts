import type { ProductRecord } from "@/lib/mock-products";

/**
 * Celigo/NetSuite export record shape (from Saved Search "Price Checker Item Export").
 * Field names may have spaces; we accept common variants.
 */
export type CeligoRecord = Record<string, unknown>;

const defaultCurrency = "USD" as const;
const defaultUpdatedAt = () => new Date().toISOString();

function getString(record: CeligoRecord, ...keys: string[]): string {
  for (const key of keys) {
    const v = record[key];
    if (v != null && typeof v === "string") return v.trim();
    if (v != null && typeof v === "number") return String(v);
  }
  return "";
}

/** Plain or currency-formatted amounts: "12", "12.5", "$1,234.56", "-3.00". */
const AMOUNT_PATTERN = /^-?\$?\s*(?:\d{1,3}(?:,\d{3})+|\d+)(?:\.\d+)?$|^-?\$?\s*\.\d+$/;

function parseAmount(v: unknown): number | null | "absent" {
  if (v == null) return "absent";
  if (typeof v === "number") return Number.isFinite(v) ? v : null;
  if (typeof v === "string") {
    const t = v.trim();
    if (!t) return "absent";
    if (!AMOUNT_PATTERN.test(t)) return null;
    const n = Number(t.replace(/[$,\s]/g, ""));
    return Number.isFinite(n) ? n : null;
  }
  return null; // boolean, object, etc.
}

/**
 * Retail price: the first present field decides. A present but malformed value
 * ("1.2.3", "1e2", "N/A", true, {}) rejects the record (null) rather than silently
 * falling back to a different price field. Blank/missing fields fall through.
 */
function getStrictAmount(record: CeligoRecord, ...keys: string[]): number | null {
  for (const key of keys) {
    const parsed = parseAmount(record[key]);
    if (parsed === "absent") continue;
    return parsed;
  }
  return null;
}

/** Lenient: first well-formed value among `keys`, skipping malformed ones; else 0. */
function getNumber(record: CeligoRecord, ...keys: string[]): number {
  for (const key of keys) {
    const parsed = parseAmount(record[key]);
    if (typeof parsed === "number") return parsed;
  }
  return 0;
}

const PRICE_KEYS = ["Price (Variant)", "price", "basePrice", "unitPrice"] as const;

/** NetSuite/Celigo often sends Sales Description as HTML (e.g. `<p>...</p>`). */
function plainTextFromRichText(raw: string): string {
  return raw.replace(/<[^>]*>/g, "").replace(/\s+/g, " ").trim();
}

/** Explain why celigoRecordToProduct would reject a record (for logging). */
export function describeCeligoRecordProblem(record: CeligoRecord): {
  missingFields: string[];
  receivedKeys: string[];
} {
  const missingFields: string[] = [];
  if (!getString(record, "internalId", "internalid", "internal_id", "id")) missingFields.push("id");
  if (!getString(record, "UPC Code (Variant)", "upcCode", "barcode", "UPC", "upc")) missingFields.push("barcode (UPC)");
  if (
    !getString(record, "Display Name", "displayName", "name", "Item Name (Variant)", "Item Name", "itemName", "itemid", "sku")
  ) missingFields.push("name");
  const price = getStrictAmount(record, ...PRICE_KEYS);
  if (price == null || price < 0) missingFields.push("price");
  return { missingFields, receivedKeys: Object.keys(record).slice(0, 50) };
}

/**
 * Best-effort identifiers from a raw record, for audit logging even when the
 * record can't be mapped (Celigo's error CSV keys rows by NetSuite internal id).
 */
export function extractCeligoIdentifiers(record: CeligoRecord): {
  itemId: string | null;
  barcode: string | null;
  sku: string | null;
} {
  const itemId = getString(record, "internalId", "internalid", "internal_id", "id");
  const barcode = getString(record, "UPC Code (Variant)", "upcCode", "barcode", "UPC", "upc");
  const sku = getString(record, "Item Name (Variant)", "itemName", "sku", "Item Name");
  return { itemId: itemId || null, barcode: barcode || null, sku: sku || null };
}

/** Like parseCeligoPayload, but also reports records that were skipped and why. */
export function analyzeCeligoPayload(body: unknown): {
  products: ProductRecord[];
  skipped: { itemId: string | null; barcode: string | null; sku: string | null; missingFields: string[] }[];
} {
  const products: ProductRecord[] = [];
  const skipped: {
    itemId: string | null;
    barcode: string | null;
    sku: string | null;
    missingFields: string[];
  }[] = [];
  if (body == null || typeof body !== "object") return { products, skipped };
  const payload = body as { page_of_records?: unknown[]; products?: unknown[] };
  const records = payload.page_of_records ?? payload.products;
  if (!Array.isArray(records)) return { products, skipped };
  for (const item of records) {
    const container = item && typeof item === "object" ? (item as Record<string, unknown>) : null;
    const rawRecord =
      container && container.record && typeof container.record === "object"
        ? (container.record as CeligoRecord)
        : (container as CeligoRecord | null);
    if (!rawRecord) {
      skipped.push({ itemId: null, barcode: null, sku: null, missingFields: ["record"] });
      continue;
    }
    const product = celigoRecordToProduct(rawRecord);
    if (product) {
      products.push(product);
    } else {
      skipped.push({
        ...extractCeligoIdentifiers(rawRecord),
        missingFields: describeCeligoRecordProblem(rawRecord).missingFields,
      });
    }
  }
  return { products, skipped };
}

/**
 * Map a single Celigo/NetSuite export record to our ProductRecord.
 * Supports field names from "Price Checker Item Export" Saved Search.
 */
export function celigoRecordToProduct(record: CeligoRecord): ProductRecord | null {
  const id =
    getString(record, "internalId", "internalid", "internal_id", "id") ||
    getString(record, "id");
  const barcode = getString(
    record,
    "UPC Code (Variant)",
    "upcCode",
    "barcode",
    "UPC",
    "upc"
  );
  const name = getString(
    record,
    "Display Name",
    "displayName",
    "name",
    "Item Name (Variant)",
    "Item Name",
    "itemName",
    "itemid",
    "sku"
  );
  const sku = getString(
    record,
    "Item Name (Variant)",
    "itemName",
    "sku",
    "Item Name",
    "Display Name"
  ) || name || id;
  const description = plainTextFromRichText(
    getString(
      record,
      "Sales Description",
      "salesDescription",
      "description",
    ),
  );
  // A missing or unparseable retail price is rejected rather than shown as $0.00.
  // An explicit 0 from NetSuite is kept (service items, unpriced items).
  const price = getStrictAmount(record, ...PRICE_KEYS);
  const rawWholesale = getNumber(
    record,
    "Wholesale Price",
    "wholesalePrice",
    "wholesale_price",
    "Wholesale"
  );
  const wholesalePrice = rawWholesale > 0 ? rawWholesale : null;
  const imageUrl =
    getString(record, "Images", "images", "imageUrl", "image_url", "dataURI", "dataUrl") ||
    "";

  const sourceUpdatedAt =
    getString(
      record,
      "Last Modified",
      "Last Modified Date",
      "lastModifiedDate",
      "lastModified",
      "modified",
      "updatedAt",
      "updated_at"
    );
  const updatedAt = sourceUpdatedAt || defaultUpdatedAt();

  // Negative retail prices are rejected along with missing/malformed ones.
  if (!id || !barcode || !name || price == null || price < 0) {
    return null;
  }

  return {
    id: String(id),
    barcode: String(barcode),
    sku: sku || id,
    name: String(name),
    description: description || name,
    price: Number(price),
    wholesalePrice: wholesalePrice,
    currency: defaultCurrency,
    imageUrl: imageUrl || "",
    updatedAt,
    updatedAtFromSource: Boolean(sourceUpdatedAt),
  };
}

/**
 * Parse Celigo export payload: { page_of_records: [ record | { record }, ... ] }.
 * Returns array of ProductRecord; skips records that can't be mapped.
 */
export function parseCeligoPayload(body: unknown): ProductRecord[] {
  if (body == null || typeof body !== "object") return [];
  const payload = body as { page_of_records?: unknown[]; products?: unknown[] };
  const records = payload.page_of_records ?? payload.products;
  if (!Array.isArray(records)) return [];
  const products: ProductRecord[] = [];
  for (const item of records) {
    const container = item && typeof item === "object" ? (item as Record<string, unknown>) : null;
    const rawRecord =
      container && container.record && typeof container.record === "object"
        ? (container.record as CeligoRecord)
        : (container as CeligoRecord | null);
    if (!rawRecord) continue;
    const product = celigoRecordToProduct(rawRecord);
    if (product) products.push(product);
  }
  return products;
}
