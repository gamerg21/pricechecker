import { NextResponse } from "next/server";
import { getHealthReport } from "@/lib/health";
import { APP_VERSION } from "@/lib/version";

export const dynamic = "force-dynamic";

/**
 * Unauthenticated, minimal health check for local monitoring (scripts/health-alert.sh).
 * Aggregate numbers only. 200 for ok/degraded, 503 when the database is unreadable.
 * Keep it off the public nginx site: only /api/sync/products should be exposed.
 */
export async function GET() {
  const report = await getHealthReport();
  // version lets scripts/auto-update.sh confirm the release it switched to is the one answering.
  return NextResponse.json({ ...report, version: APP_VERSION }, {
    status: report.status === "down" ? 503 : 200,
    headers: { "Cache-Control": "no-store" },
  });
}
