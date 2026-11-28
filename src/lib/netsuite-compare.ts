/**
 * NetSuite compare report: a dry run that compares a FULL NetSuite item export
 * (same CSV format the importer accepts) against the local `products` table.
 * Reads only; never writes products.
 *
 * Keyed by NetSuite internal id, with the UPC as secondary key. UPCs are kept as
 * strings throughout, so leading zeros are preserved.
 */
import db from "@/lib/db";
import type { CompareSummary } from "@/lib/app-settings-repository";
import { rowToRecord } from "@/lib/csv-parser";
import {
  celigoRecordToProduct,
  describeCeligoRecordProblem,
  extractCeligoIdentifiers,
} from "@/lib/celigo-mapper";
import type { ProductRecord } from "@/lib/mock-products";
import { isPlaceholderBarcode } from "@/lib/product-import-normalizer";

/** Hard cap per list in the response; the UI shows the first 200 and downloads the rest. */
const LIST_ROW_CAP = 50_000;

export type CompareCell = string | number | null;

export type CompareListKey = keyof CompareSummary["counts"];

export type CompareList = {
  key: CompareListKey;
  title: string;
  description: string;
  /** Column keys whose values are NetSuite item ids (rendered as links). */
  idColumns: string[];
  columns: { key: string; label: string; numeric?: boolean }[];
  total: number;
  truncated: boolean;
  rows: Record<string, CompareCell>[];
};

export type CompareReport = {
  summary: Omit<CompareSummary, "comparedAt" | "fileName" | "fileSize" | "actor" | "durationMs">;
  lists: CompareList[];
};

type LocalRow = {
  id: string;
  barcode: string;
  sku: string;
  name: string;
  price: number;
  wholesale_price: number | null;
  last_seen_at: number | null;
  updated_at: string;
};

type ExportEntry = {
  /** 1-based spreadsheet row number (header is row 1). */
  rowNum: number;
  id: string;
  barcode: string;
  sku: string;
  name: string;
  product: ProductRecord | null;
  /** Why the row can't be imported as-is (empty when importable). */
  missing: string[];
};

const byId = (a: string, b: string) => a.localeCompare(b, "en", { numeric: true });

function round2(n: number): number {
  return Math.round(n * 100) / 100;
}

function samePrice(a: number | null, b: number | null): boolean {
  if (a == null || b == null) return a == null && b == null;
  return Math.round(a * 10_000) === Math.round(b * 10_000);
}

function stripLeadingZeros(upc: string): string {
  return upc.replace(/^0+/, "");
}

function toList(
  meta: Omit<CompareList, "total" | "truncated" | "rows">,
  rows: Record<string, CompareCell>[],
): CompareList {
  return {
    ...meta,
    total: rows.length,
    truncated: rows.length > LIST_ROW_CAP,
    rows: rows.length > LIST_ROW_CAP ? rows.slice(0, LIST_ROW_CAP) : rows,
  };
}

/** Build the report from a parsed CSV table (first row = headers). */
export function buildCompareReport(table: string[][]): CompareReport {
  const headers = table[0].map((h) => h.trim());
  const exportRows = table.length - 1;

  // --- Export side -----------------------------------------------------------
  const entries = new Map<string, ExportEntry>();
  const noIdRows: ExportEntry[] = [];
  let duplicateIdRows = 0;
  let exportZeroPriceRows = 0;

  for (let r = 1; r < table.length; r++) {
    const record = rowToRecord(headers, table[r]);
    const ids = extractCeligoIdentifiers(record);
    const product = celigoRecordToProduct(record);
    const missing: string[] = [];
    if (!product) {
      for (const field of describeCeligoRecordProblem(record).missingFields) {
        missing.push(field === "barcode (UPC)" ? "UPC" : field);
      }
    }
    const barcode = ids.barcode ?? "";
    if (barcode && isPlaceholderBarcode(barcode)) missing.push(`placeholder UPC "${barcode}"`);
    if (product && product.price <= 0) exportZeroPriceRows += 1;

    const entry: ExportEntry = {
      rowNum: r + 1,
      id: ids.itemId ?? "",
      barcode,
      sku: ids.sku ?? product?.sku ?? "",
      name: product?.name ?? String(record["Display Name"] ?? record["Item Name (Variant)"] ?? "").trim(),
      product,
      missing,
    };
    if (!entry.id) {
      noIdRows.push(entry);
      continue;
    }
    const prior = entries.get(entry.id);
    if (prior) {
      duplicateIdRows += 1;
      // Keep an importable row over an unimportable one; otherwise the later row wins.
      if (prior.missing.length === 0 && entry.missing.length > 0) continue;
    }
    entries.set(entry.id, entry);
  }

  // --- Local side --------------------------------------------------------------
  const localRows = db
    .prepare(
      `SELECT id, barcode, sku, name, price, wholesale_price, last_seen_at, updated_at FROM products`,
    )
    .all() as LocalRow[];
  const localById = new Map(localRows.map((p) => [p.id, p]));
  const localIdByBarcode = new Map(localRows.map((p) => [p.barcode, p.id]));

  // (a) in export, missing locally
  const missingLocally: Record<string, CompareCell>[] = [];
  // (c) price differences, (d) barcode mismatches
  const priceDiffs: Record<string, CompareCell>[] = [];
  const barcodeMismatches: Record<string, CompareCell>[] = [];
  // (e) UPC -> ids within the export
  const idsByUpc = new Map<string, string[]>();

  for (const e of entries.values()) {
    if (e.barcode && !isPlaceholderBarcode(e.barcode)) {
      const list = idsByUpc.get(e.barcode);
      if (list) list.push(e.id);
      else idsByUpc.set(e.barcode, [e.id]);
    }

    const local = localById.get(e.id);
    if (!local) {
      const holder = e.barcode ? localIdByBarcode.get(e.barcode) : undefined;
      missingLocally.push({
        id: e.id,
        barcode: e.barcode || null,
        sku: e.sku || null,
        name: e.name || null,
        price: e.product?.price ?? null,
        importable: e.missing.length === 0 ? "yes" : "no",
        problem: [
          ...e.missing.map((m) => (m.startsWith("placeholder") ? m : `missing ${m}`)),
          ...(holder ? [`UPC is on item ${holder} locally`] : []),
        ].join("; ") || null,
        row: e.rowNum,
      });
      continue;
    }

    if (e.product) {
      const exportWholesale = e.product.wholesalePrice ?? null;
      const localWholesale = local.wholesale_price != null ? Number(local.wholesale_price) : null;
      const retailDiffers = !samePrice(Number(local.price), e.product.price);
      const wholesaleDiffers = !samePrice(localWholesale, exportWholesale);
      if (retailDiffers || wholesaleDiffers) {
        priceDiffs.push({
          id: e.id,
          barcode: local.barcode,
          name: local.name,
          local_price: Number(local.price),
          export_price: e.product.price,
          price_delta: retailDiffers ? round2(e.product.price - Number(local.price)) : null,
          local_wholesale: localWholesale,
          export_wholesale: exportWholesale,
          wholesale_delta:
            wholesaleDiffers && localWholesale != null && exportWholesale != null
              ? round2(exportWholesale - localWholesale)
              : null,
        });
      }
    }

    if (e.barcode && e.barcode !== local.barcode) {
      const holder = localIdByBarcode.get(e.barcode);
      const notes: string[] = [];
      if (stripLeadingZeros(e.barcode) === stripLeadingZeros(local.barcode)) {
        notes.push("differs only by leading zeros");
      }
      if (holder && holder !== e.id) notes.push(`export UPC is on item ${holder} locally`);
      barcodeMismatches.push({
        id: e.id,
        name: local.name,
        local_barcode: local.barcode,
        export_barcode: e.barcode,
        export_upc_holder: holder && holder !== e.id ? holder : null,
        note: notes.join("; ") || null,
      });
    }
  }

  // (b) local, not in export
  const localNotInExport: Record<string, CompareCell>[] = localRows
    .filter((p) => !entries.has(p.id))
    .sort((a, b) => (a.last_seen_at ?? 0) - (b.last_seen_at ?? 0) || byId(a.id, b.id))
    .map((p) => ({
      id: p.id,
      barcode: p.barcode,
      sku: p.sku,
      name: p.name,
      price: Number(p.price),
      last_seen_at: p.last_seen_at != null ? new Date(p.last_seen_at).toISOString() : null,
      source_updated_at: p.updated_at,
    }));

  // (e) shared UPCs
  const sharedUpcs: Record<string, CompareCell>[] = [];
  for (const [upc, ids] of idsByUpc) {
    if (ids.length < 2) continue;
    ids.sort(byId);
    sharedUpcs.push({
      barcode: upc,
      id_count: ids.length,
      ids: ids.join(" "),
      local_holder: localIdByBarcode.get(upc) ?? null,
    });
  }
  sharedUpcs.sort((a, b) => Number(b.id_count) - Number(a.id_count) || String(a.barcode).localeCompare(String(b.barcode)));

  // (f) rows with no UPC / price / id (or otherwise not importable)
  const missingData: Record<string, CompareCell>[] = [...entries.values(), ...noIdRows]
    .filter((e) => e.missing.length > 0 || !e.id)
    .sort((a, b) => a.rowNum - b.rowNum)
    .map((e) => ({
      row: e.rowNum,
      id: e.id || null,
      barcode: e.barcode || null,
      sku: e.sku || null,
      name: e.name || null,
      missing: e.missing.join(", ") || null,
      in_catalog: e.id && localById.has(e.id) ? "yes" : "no",
    }));

  missingLocally.sort((a, b) => byId(String(a.id), String(b.id)));
  priceDiffs.sort(
    (a, b) =>
      Math.abs(Number(b.price_delta ?? 0)) - Math.abs(Number(a.price_delta ?? 0)) ||
      byId(String(a.id), String(b.id)),
  );
  barcodeMismatches.sort((a, b) => byId(String(a.id), String(b.id)));

  const lists: CompareList[] = [
    toList(
      {
        key: "missingLocally",
        title: "In the export but missing locally",
        description:
          "NetSuite items that should be in the catalog but are not. Rows marked not importable would be rejected by the sync and the CSV import as they are.",
        idColumns: ["id"],
        columns: [
          { key: "id", label: "NetSuite id" },
          { key: "barcode", label: "UPC" },
          { key: "sku", label: "SKU" },
          { key: "name", label: "Name" },
          { key: "price", label: "Price", numeric: true },
          { key: "importable", label: "Importable" },
          { key: "problem", label: "Problem" },
          { key: "row", label: "CSV row", numeric: true },
        ],
      },
      missingLocally,
    ),
    toList(
      {
        key: "localNotInExport",
        title: "Local but not in the export",
        description:
          "Products the kiosk can still show that the export does not include: likely inactive or removed in NetSuite. Oldest last-seen first. Only meaningful when the export is a full, unfiltered list.",
        idColumns: ["id"],
        columns: [
          { key: "id", label: "NetSuite id" },
          { key: "barcode", label: "UPC" },
          { key: "sku", label: "SKU" },
          { key: "name", label: "Name" },
          { key: "price", label: "Price", numeric: true },
          { key: "last_seen_at", label: "Last seen (UTC)" },
          { key: "source_updated_at", label: "Source last modified" },
        ],
      },
      localNotInExport,
    ),
    toList(
      {
        key: "priceDiffs",
        title: "Price differences",
        description:
          "Same NetSuite id, different retail or wholesale price. Largest retail change first. Delta = export − local.",
        idColumns: ["id"],
        columns: [
          { key: "id", label: "NetSuite id" },
          { key: "barcode", label: "UPC" },
          { key: "name", label: "Name" },
          { key: "local_price", label: "Local retail", numeric: true },
          { key: "export_price", label: "Export retail", numeric: true },
          { key: "price_delta", label: "Retail Δ", numeric: true },
          { key: "local_wholesale", label: "Local wholesale", numeric: true },
          { key: "export_wholesale", label: "Export wholesale", numeric: true },
          { key: "wholesale_delta", label: "Wholesale Δ", numeric: true },
        ],
      },
      priceDiffs,
    ),
    toList(
      {
        key: "barcodeMismatches",
        title: "UPC mismatches for the same id",
        description:
          "The local product has a different UPC than the export for the same NetSuite id. A scan of the export UPC will not find this item.",
        idColumns: ["id", "export_upc_holder"],
        columns: [
          { key: "id", label: "NetSuite id" },
          { key: "name", label: "Name" },
          { key: "local_barcode", label: "Local UPC" },
          { key: "export_barcode", label: "Export UPC" },
          { key: "export_upc_holder", label: "Export UPC held by" },
          { key: "note", label: "Note" },
        ],
      },
      barcodeMismatches,
    ),
    toList(
      {
        key: "sharedUpcs",
        title: "UPCs shared by more than one id in the export",
        description:
          "Only one product can own a UPC locally, so these items overwrite each other on every sync. Local holder is the id that currently owns the UPC.",
        idColumns: ["local_holder"],
        columns: [
          { key: "barcode", label: "UPC" },
          { key: "id_count", label: "Ids", numeric: true },
          { key: "ids", label: "NetSuite ids" },
          { key: "local_holder", label: "Local holder" },
        ],
      },
      sharedUpcs,
    ),
    toList(
      {
        key: "missingData",
        title: "Export rows with no UPC or no price",
        description:
          "Rows missing a UPC (or with a placeholder UPC), a price, a name, or an id. The sync and the CSV import reject these.",
        idColumns: ["id"],
        columns: [
          { key: "row", label: "CSV row", numeric: true },
          { key: "id", label: "NetSuite id" },
          { key: "barcode", label: "UPC" },
          { key: "sku", label: "SKU" },
          { key: "name", label: "Name" },
          { key: "missing", label: "Missing" },
          { key: "in_catalog", label: "In catalog" },
        ],
      },
      missingData,
    ),
  ];

  const counts = Object.fromEntries(lists.map((l) => [l.key, l.total])) as CompareSummary["counts"];
  return {
    summary: {
      exportRows,
      exportIds: entries.size,
      duplicateIdRows,
      exportZeroPriceRows,
      localProducts: localRows.length,
      counts,
    },
    lists,
  };
}
