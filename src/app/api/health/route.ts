import { NextResponse } from "next/server";
import { getHealthReport } from "@/lib/health";
import { getSyncGateReport } from "@/lib/sync-pause";
import { APP_VERSION } from "@/lib/version";

export const dynamic = "force-dynamic";

/**
 * Unauthenticated, minimal health check for local monitoring (scripts/health-alert.sh).
 * Aggregate numbers only. 200 for ok/degraded, 503 when the database is unreadable.
 * Keep it off the public nginx site: only /api/sync/products should be exposed.
 */
export async function GET() {
  const report = await getHealthReport();
  // version lets scripts/auto-update.sh confirm the release it switched to is the one answering;
  // syncGate lets it confirm this process honours its sync pause: enabled, paused right now,
  // and a hash of the watched paths (booleans and a hash only; no paths, no secrets).
  return NextResponse.json({ ...report, version: APP_VERSION, syncGate: getSyncGateReport() }, {
    status: report.status === "down" ? 503 : 200,
    headers: { "Cache-Control": "no-store" },
  });
}
