import { NextResponse } from "next/server";
import { getHealthReport } from "@/lib/health";

export const dynamic = "force-dynamic";

/**
 * Unauthenticated, minimal health check for local monitoring (scripts/health-alert.sh).
 * Aggregate numbers only. 200 for ok/degraded, 503 when the database is unreadable.
 * Keep it off the public nginx site: only /api/sync/products should be exposed.
 */
export async function GET() {
  const report = await getHealthReport();
  return NextResponse.json(report, {
    status: report.status === "down" ? 503 : 200,
    headers: { "Cache-Control": "no-store" },
  });
}
