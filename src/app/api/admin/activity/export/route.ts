import { adminApiGuard, getAdminContext, logAdminAction } from "@/lib/admin-audit";
import { parseActivityFilters } from "@/lib/activity-filters";
import { listApiActivityChunk, type ApiActivityRecord } from "@/lib/api-activity-repository";

export const dynamic = "force-dynamic";

const ROUTE = "/api/admin/activity/export";
const EXPORT_ROW_CAP = 100_000;
const CHUNK_SIZE = 1_000;

const COLUMNS: [string, (r: ApiActivityRecord) => unknown][] = [
  ["created_at", (r) => r.createdAt],
  ["route", (r) => r.route],
  ["method", (r) => r.method],
  ["status", (r) => r.status],
  ["level", (r) => r.level],
  ["outcome", (r) => r.outcome],
  ["item_id", (r) => r.itemId],
  ["barcode", (r) => r.barcode],
  ["sku", (r) => r.sku],
  ["reason", (r) => r.reason],
  ["message", (r) => r.message],
  ["actor", (r) => r.actor],
  ["client_ip", (r) => r.clientIp],
  ["request_id", (r) => r.requestId],
  ["duration_ms", (r) => r.durationMs],
  ["detail_json", (r) => (r.detail ? JSON.stringify(r.detail) : null)],
  ["payload", (r) => r.payload],
  ["id", (r) => r.id],
];

function csvCell(value: unknown): string {
  if (value == null) return "";
  let s = String(value);
  // Neutralize spreadsheet formula injection from attacker-controlled payload text.
  if (/^[=+\-@\t\r]/.test(s)) s = `'${s}`;
  return /[",\n\r]/.test(s) ? `"${s.replace(/"/g, '""')}"` : s;
}

export async function GET(request: Request) {
  const denied = await adminApiGuard();
  if (denied) return denied;

  const ctx = await getAdminContext(request);
  const filters = parseActivityFilters(new URL(request.url).searchParams);
  logAdminAction(ctx, {
    route: ROUTE,
    method: "GET",
    status: 200,
    level: "info",
    outcome: "export",
    message: "Activity log exported to CSV",
    detail: { filters },
  });

  const encoder = new TextEncoder();
  let cursor: { createdAt: string; id: string } | null = null;
  let emitted = 0;
  const stream = new ReadableStream<Uint8Array>({
    start(controller) {
      controller.enqueue(encoder.encode(`${COLUMNS.map(([name]) => name).join(",")}\r\n`));
    },
    pull(controller) {
      const limit = Math.min(CHUNK_SIZE, EXPORT_ROW_CAP - emitted);
      const rows = limit > 0 ? listApiActivityChunk(filters, cursor, limit) : [];
      if (rows.length === 0) {
        controller.close();
        return;
      }
      emitted += rows.length;
      const last = rows[rows.length - 1];
      cursor = { createdAt: last.createdAt, id: last.id };
      controller.enqueue(
        encoder.encode(
          rows.map((r) => `${COLUMNS.map(([, get]) => csvCell(get(r))).join(",")}\r\n`).join(""),
        ),
      );
    },
  });

  const stamp = new Date().toISOString().slice(0, 19).replace(/[:T]/g, "-");
  return new Response(stream, {
    headers: {
      "Content-Type": "text/csv; charset=utf-8",
      "Content-Disposition": `attachment; filename="activity-${stamp}.csv"`,
      "Cache-Control": "no-store",
    },
  });
}
