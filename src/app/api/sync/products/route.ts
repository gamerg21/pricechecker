import { createHash, timingSafeEqual } from "node:crypto";
import { NextResponse } from "next/server";
import {
  appendApiActivity,
  type AppendApiActivityInput,
} from "@/lib/api-activity-repository";
import { ProductRecord } from "@/lib/mock-products";
import {
  analyzeCeligoPayload,
  celigoRecordToProduct,
  describeCeligoRecordProblem,
  extractCeligoIdentifiers,
} from "@/lib/celigo-mapper";
import { normalizeImportBatch } from "@/lib/product-import-normalizer";
import { getProductCount, upsertProductsDetailed } from "@/lib/products-repository";
import {
  capturePayload,
  elapsedMs,
  getRequestMeta,
  type RequestMeta,
} from "@/lib/request-meta";
import { isSyncPaused, SYNC_PAUSE_RETRY_AFTER_SECONDS } from "@/lib/sync-pause";

const SYNC_ROUTE = "/api/sync/products";
/** Cap on per-item detail lists stored in detail_json for batch payloads. */
const DETAIL_LIST_CAP = 25;

type LogEntry = Omit<AppendApiActivityInput, "route" | "method" | "requestId" | "clientIp" | "durationMs">;

function logSync(meta: RequestMeta, entry: LogEntry) {
  try {
    appendApiActivity({
      route: SYNC_ROUTE,
      method: "POST",
      requestId: meta.requestId,
      clientIp: meta.clientIp,
      durationMs: elapsedMs(meta),
      ...entry,
    });
  } catch {
    // Avoid breaking API responses if the activity table is unavailable.
  }
}

type SyncPayload = {
  products?: ProductRecord[];
  page_of_records?: unknown[];
};

type SkippedRecord = ReturnType<typeof analyzeCeligoPayload>["skipped"][number];

function hasRequiredFields(product: Partial<ProductRecord>) {
  return Boolean(
    product.id &&
      product.barcode &&
      product.sku &&
      product.name &&
      typeof product.price === "number" &&
      Number.isFinite(product.price) &&
      product.price >= 0 &&
      product.currency &&
      product.imageUrl != null &&
      product.updatedAt,
  );
}

/** Ensure wholesalePrice defaults to null when not provided via direct API. */
function normalizeProduct(product: ProductRecord): ProductRecord {
  return {
    ...product,
    wholesalePrice: product.wholesalePrice ?? null,
  };
}

function normalizePayload(body: SyncPayload): {
  products: ProductRecord[];
  skipped: SkippedRecord[];
} {
  if (body.page_of_records != null) {
    return analyzeCeligoPayload(body);
  }
  if (Array.isArray(body.products)) {
    return { products: body.products, skipped: [] };
  }
  const single = celigoRecordToProduct(body as Record<string, unknown>);
  if (single) return { products: [single], skipped: [] };
  return { products: [], skipped: [] };
}

/** Constant-time comparison (hashing first makes the lengths equal). */
function keysMatch(provided: string, expected: string): boolean {
  const a = createHash("sha256").update(provided).digest();
  const b = createHash("sha256").update(expected).digest();
  return timingSafeEqual(a, b);
}

export async function POST(request: Request) {
  const meta = getRequestMeta(request);

  const syncKey = process.env.SYNC_API_KEY?.trim();
  if (!syncKey) {
    // Fail closed: this is the one internet-facing route. Only a non-production
    // build (local dev) may run without a key.
    if (process.env.NODE_ENV === "production") {
      logSync(meta, {
        status: 503,
        level: "error",
        outcome: "not_configured",
        message: "Sync rejected: SYNC_API_KEY is not configured on the server",
        reason: "SYNC_API_KEY not set",
      });
      return NextResponse.json({ error: "Sync is not configured" }, { status: 503 });
    }
  } else {
    const providedKey = request.headers.get("x-sync-key");
    if (!providedKey || !keysMatch(providedKey, syncKey)) {
      // Never log the provided key; only whether one was sent.
      logSync(meta, {
        status: 401,
        level: "error",
        outcome: "unauthorized",
        message: "Sync rejected: invalid or missing x-sync-key",
        reason: providedKey ? "invalid x-sync-key" : "missing x-sync-key",
      });
      return NextResponse.json({ error: "Unauthorized" }, { status: 401 });
    }
  }

  if (isSyncPaused()) {
    // An update is switching releases: accept nothing (it could be rolled back with the
    // database), so the sender keeps the records and retries. Not counted as an error.
    logSync(meta, {
      status: 503,
      level: "info",
      outcome: "paused",
      message: "Sync paused: a release update is in progress; the sender should retry",
      reason: "update in progress",
    });
    return NextResponse.json(
      { error: "Sync is paused while the server updates; retry later" },
      {
        status: 503,
        headers: { "Retry-After": String(SYNC_PAUSE_RETRY_AFTER_SECONDS) },
      },
    );
  }

  let rawBody = "";
  let parsed: unknown;
  try {
    rawBody = await request.text();
    parsed = JSON.parse(rawBody);
  } catch {
    logSync(meta, {
      status: 400,
      level: "error",
      outcome: "invalid_json",
      message: "Sync failed: invalid JSON body",
      reason: "invalid JSON",
      payload: capturePayload(rawBody),
      detail: { bodyBytes: Buffer.byteLength(rawBody, "utf8") },
    });
    return NextResponse.json({ error: "Invalid JSON payload" }, { status: 400 });
  }

  const isObjectBody = parsed != null && typeof parsed === "object" && !Array.isArray(parsed);
  const body = (isObjectBody ? parsed : {}) as SyncPayload;
  const { products, skipped } = normalizePayload(body);

  if (products.length === 0) {
    // A single bare NetSuite record that couldn't be mapped: say which fields are missing.
    const isBareRecord =
      isObjectBody &&
      body.page_of_records == null &&
      !Array.isArray(body.products) &&
      Object.keys(body).length > 0;
    if (isBareRecord) {
      const record = body as Record<string, unknown>;
      const problem = describeCeligoRecordProblem(record);
      const ids = extractCeligoIdentifiers(record);
      logSync(meta, {
        status: 400,
        level: "error",
        outcome: "rejected",
        message: `Sync rejected: record missing required field(s): ${problem.missingFields.join(", ")}`,
        reason: `missing: ${problem.missingFields.join(", ")}`,
        ...ids,
        detail: problem,
        payload: capturePayload(parsed),
      });
      return NextResponse.json(
        {
          error: `Record missing required field(s): ${problem.missingFields.join(", ")}`,
          ...problem,
        },
        { status: 400 },
      );
    }
    const onlySkipped = skipped.length === 1 ? skipped[0] : null;
    logSync(meta, {
      status: 400,
      level: "error",
      outcome: "rejected",
      message:
        skipped.length > 0
          ? `Sync rejected: none of ${skipped.length} record(s) could be mapped`
          : "Sync rejected: empty payload (no products or page_of_records)",
      reason:
        onlySkipped
          ? `missing: ${onlySkipped.missingFields.join(", ")}`
          : skipped.length > 0
            ? "no mappable records"
            : "empty payload",
      itemId: onlySkipped?.itemId ?? null,
      barcode: onlySkipped?.barcode ?? null,
      sku: onlySkipped?.sku ?? null,
      detail:
        skipped.length > 0
          ? { skippedCount: skipped.length, skipped: skipped.slice(0, DETAIL_LIST_CAP) }
          : null,
      payload: capturePayload(parsed),
    });
    return NextResponse.json(
      {
        error:
          "Expected payload: { products: ProductRecord[] } or { page_of_records: Record[] } (Celigo export format)",
      },
      { status: 400 },
    );
  }

  const invalidProducts = products.filter(
    (product) => !hasRequiredFields(product),
  );
  if (invalidProducts.length > 0) {
    const single = products.length === 1 ? products[0] : null;
    logSync(meta, {
      status: 400,
      level: "error",
      outcome: "rejected",
      message: "Sync rejected: one or more products missing required fields",
      reason: "products[] entries missing required fields",
      itemId: single?.id ? String(single.id) : null,
      barcode: single?.barcode ? String(single.barcode) : null,
      sku: single?.sku ? String(single.sku) : null,
      detail: {
        invalidCount: invalidProducts.length,
        batchSize: products.length,
        invalidIds: invalidProducts
          .slice(0, DETAIL_LIST_CAP)
          .map((p) => (p?.id != null ? String(p.id) : null)),
      },
      payload: capturePayload(parsed),
    });
    return NextResponse.json(
      { error: "One or more products are missing required fields" },
      { status: 400 },
    );
  }

  const normalizedProducts = normalizeImportBatch(products.map(normalizeProduct));
  const dedupedWithinBatch = products.length - normalizedProducts.length;
  const single = normalizedProducts.length === 1 ? normalizedProducts[0] : null;
  const ids = single
    ? { itemId: single.id, barcode: single.barcode, sku: single.sku }
    : { itemId: null, barcode: null, sku: null };

  let result: ReturnType<typeof upsertProductsDetailed>;
  try {
    result = upsertProductsDetailed(normalizedProducts);
  } catch (err) {
    const message =
      err instanceof Error ? err.message : "Unknown error during upsert";
    logSync(meta, {
      status: 500,
      level: "error",
      outcome: "db_error",
      message: "Sync failed: database error during upsert",
      reason: message,
      ...ids,
      detail: { message, batchSize: normalizedProducts.length },
    });
    return NextResponse.json(
      { error: "Failed to persist products" },
      { status: 500 },
    );
  }

  const count = result.total;
  const totalProducts = getProductCount();
  const singleResult = single ? result.outcomes[0] : null;
  const singleOutcome = singleResult?.outcome ?? null;
  const conflicts = result.outcomes.filter((o) => o.displacedId);
  const singleMessages: Record<string, string> = {
    created: "Created product",
    updated: "Updated product",
    merged: "Merged product",
    barcode_reassigned: "Barcode moved to product",
    skipped_stale: "Skipped stale update for product",
  };
  const message = single
    ? `${singleMessages[singleOutcome ?? "updated"]} ${single.id}` +
      (singleResult?.displacedId ? ` (barcode ${single.barcode} was on item ${singleResult.displacedId})` : "")
    : `Upserted ${count} product(s): ${result.created} new, ${result.updated + result.merged + result.barcode_reassigned} updated` +
      (conflicts.length ? `, ${conflicts.length} barcode conflict(s)` : "");
  logSync(meta, {
    status: 200,
    level: "success",
    outcome: singleOutcome ?? "batch",
    message,
    ...ids,
    detail: {
      upsertedCount: count,
      createdCount: result.created,
      updatedCount: result.updated,
      mergedCount: result.merged,
      barcodeReassignedCount: result.barcode_reassigned,
      skippedStaleCount: result.skipped_stale,
      priceChangeCount: result.price_changes,
      ...(singleResult?.displacedId ? { displacedId: singleResult.displacedId } : {}),
      ...(!single && conflicts.length
        ? {
            barcodeConflicts: conflicts
              .slice(0, DETAIL_LIST_CAP)
              .map((o) => ({ id: o.id, barcode: o.barcode, displacedId: o.displacedId, outcome: o.outcome })),
          }
        : {}),
      totalProducts,
      batchSize: normalizedProducts.length,
      originalBatchSize: products.length,
      dedupedWithinBatch,
      ...(single ? {} : {
        createdIds: result.outcomes
          .filter((o) => o.outcome === "created")
          .slice(0, DETAIL_LIST_CAP)
          .map((o) => o.id),
      }),
      ...(skipped.length > 0
        ? { skippedCount: skipped.length, skipped: skipped.slice(0, DETAIL_LIST_CAP) }
        : {}),
    },
  });

  return NextResponse.json(
    {
      success: true,
      upsertedCount: count,
      totalProducts,
      dedupedWithinBatch,
      // Additive fields (older clients ignore them).
      createdCount: result.created,
      updatedCount: result.updated + result.merged + result.barcode_reassigned,
      skippedStaleCount: result.skipped_stale,
    },
    { status: 200 },
  );
}
