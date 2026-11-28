import { NextResponse } from "next/server";
import {
  adminApiGuard,
  getAdminContext,
  logAdminAction,
  type AdminContext,
} from "@/lib/admin-audit";
import { setLastCompareSummary, type CompareSummary } from "@/lib/app-settings-repository";
import { MAX_CSV_UPLOAD_BYTES, parseCsv } from "@/lib/csv-parser";
import { buildCompareReport } from "@/lib/netsuite-compare";

export const dynamic = "force-dynamic";

const ROUTE = "/api/admin/compare-csv";

/** Room for the multipart boundary and part headers around the file itself. */
const MULTIPART_OVERHEAD_BYTES = 64 * 1024;

// One compare at a time per server process: each one holds the whole export and the
// catalog in memory and blocks the event loop while it runs. globalThis so dev-mode
// module reloads share the flag.
const busyFlag = globalThis as typeof globalThis & { __netsuiteCompareRunning?: boolean };

function logCompare(
  ctx: AdminContext,
  status: number,
  level: "success" | "error",
  message: string,
  detail?: Record<string, unknown> | null,
) {
  logAdminAction(ctx, {
    route: ROUTE,
    method: "POST",
    status,
    level,
    outcome: level === "success" ? "compare" : "compare_rejected",
    message,
    detail,
  });
}

function tooLarge(ctx: AdminContext, fileSize: number, fileName?: string) {
  logCompare(ctx, 413, "error", "NetSuite compare rejected: file too large", {
    ...(fileName ? { fileName } : {}),
    fileSize,
  });
  return NextResponse.json(
    { error: `File too large (max ${MAX_CSV_UPLOAD_BYTES / 1024 / 1024} MB)` },
    { status: 413 },
  );
}

/**
 * Dry-run compare of a full NetSuite export (CSV) against the local catalog.
 * Writes no products; stores only the latest summary (app_settings) and an audit row.
 */
export async function POST(request: Request) {
  const denied = await adminApiGuard();
  if (denied) return denied;
  const ctx = await getAdminContext(request);

  // Refuse an oversized upload from its Content-Length, before buffering the body.
  const declared = Number(request.headers.get("content-length"));
  if (Number.isFinite(declared) && declared > MAX_CSV_UPLOAD_BYTES + MULTIPART_OVERHEAD_BYTES) {
    return tooLarge(ctx, declared);
  }

  if (busyFlag.__netsuiteCompareRunning) {
    logCompare(ctx, 429, "error", "NetSuite compare rejected: another compare is running");
    return NextResponse.json(
      { error: "Another NetSuite compare is already running. Try again when it has finished." },
      { status: 429, headers: { "Retry-After": "10" } },
    );
  }
  busyFlag.__netsuiteCompareRunning = true;
  try {
    return await runCompare(request, ctx);
  } finally {
    busyFlag.__netsuiteCompareRunning = false;
  }
}

async function runCompare(request: Request, ctx: AdminContext) {
  const started = Date.now();

  let formData: FormData;
  try {
    formData = await request.formData();
  } catch {
    logCompare(ctx, 400, "error", "NetSuite compare failed: could not parse form data");
    return NextResponse.json({ error: "Invalid form data" }, { status: 400 });
  }

  const file = formData.get("file");
  if (!file || !(file instanceof File)) {
    logCompare(ctx, 400, "error", "NetSuite compare failed: no file provided");
    return NextResponse.json({ error: "No CSV file provided" }, { status: 400 });
  }
  const fileName = file.name.slice(0, 200);

  if (file.size > MAX_CSV_UPLOAD_BYTES) {
    return tooLarge(ctx, file.size, fileName);
  }

  let table: string[][];
  try {
    table = parseCsv(await file.text());
  } catch (err) {
    const message = err instanceof Error ? err.message : "CSV parse error";
    logCompare(ctx, 400, "error", `NetSuite compare failed: ${message}`, { fileName });
    return NextResponse.json({ error: message }, { status: 400 });
  }

  if (table.length < 2) {
    logCompare(ctx, 400, "error", "NetSuite compare rejected: no data rows", { fileName });
    return NextResponse.json(
      { error: "CSV must have a header row and at least one data row" },
      { status: 400 },
    );
  }

  const report = buildCompareReport(table);
  if (report.summary.exportIds === 0) {
    logCompare(ctx, 400, "error", "NetSuite compare rejected: no NetSuite ids found", {
      fileName,
      exportRows: report.summary.exportRows,
    });
    return NextResponse.json(
      { error: "No NetSuite internal ids found. Is this the item export (internalid column)?" },
      { status: 400 },
    );
  }

  const summary: CompareSummary = {
    comparedAt: new Date().toISOString(),
    fileName,
    fileSize: file.size,
    actor: ctx.actor,
    durationMs: Date.now() - started,
    ...report.summary,
  };
  try {
    setLastCompareSummary(summary);
  } catch {
    // The report is still useful without the stored summary.
  }

  const c = summary.counts;
  logCompare(
    ctx,
    200,
    "success",
    `NetSuite compare of ${fileName}: ${summary.exportIds} ids, ${c.missingLocally} missing locally, ` +
      `${c.localNotInExport} not in export, ${c.priceDiffs} price diffs`,
    summary,
  );

  return NextResponse.json({ summary, lists: report.lists });
}
