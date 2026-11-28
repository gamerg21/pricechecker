/**
 * Health summary for GET /api/health and the admin dashboard.
 * Contains no secrets, product data or item ids: only aggregate numbers.
 */

const SYNC_ROUTE = "/api/sync/products";

export type HealthStatus = "ok" | "degraded" | "down";

export type HealthReport = {
  status: HealthStatus;
  checks: {
    db: "ok" | "error";
    /** Minutes since the last successful sync; null when none is recorded. */
    lastSuccessfulSyncAgeMin: number | null;
    /** Share of sync calls in the window that failed (0..1); null when there were none. */
    errorRate1h: number | null;
    errorRate24h: number | null;
    dbSizeBytes: number | null;
  };
  /** Short human-readable reasons for a non-ok status. */
  reasons: string[];
  checkedAt: string;
};

export type HealthThresholds = {
  syncStaleMinutes: number;
  errorRateThreshold: number;
  errorRateMinRequests: number;
};

function envNumber(name: string, fallback: number, min: number, max: number): number {
  const raw = process.env[name]?.trim();
  if (!raw) return fallback;
  const n = Number(raw);
  return Number.isFinite(n) && n >= min && n <= max ? n : fallback;
}

/** Thresholds from env: HEALTH_SYNC_STALE_MINUTES, HEALTH_ERROR_RATE_THRESHOLD, HEALTH_ERROR_RATE_MIN_REQUESTS. */
export function getHealthThresholds(): HealthThresholds {
  return {
    syncStaleMinutes: envNumber("HEALTH_SYNC_STALE_MINUTES", 180, 1, 525_600),
    errorRateThreshold: envNumber("HEALTH_ERROR_RATE_THRESHOLD", 0.2, 0, 1),
    errorRateMinRequests: Math.floor(envNumber("HEALTH_ERROR_RATE_MIN_REQUESTS", 20, 1, 1_000_000)),
  };
}

function rate(errors: number, total: number): number | null {
  return total > 0 ? Math.round((errors / total) * 10_000) / 10_000 : null;
}

export async function getHealthReport(now = Date.now()): Promise<HealthReport> {
  const checkedAt = new Date(now).toISOString();
  const thresholds = getHealthThresholds();
  try {
    // Imported here so a DB that can't be opened yields "down" instead of a 500.
    const { default: db } = await import("@/lib/db");
    db.prepare("SELECT 1").get();

    // All three use idx_api_activity_route_level_created.
    const countStmt = db.prepare(
      `SELECT COUNT(*) AS n FROM api_activity WHERE route = ? AND level = ? AND created_at >= ?`,
    );
    const count = (level: "success" | "error", sinceMs: number) =>
      (countStmt.get(SYNC_ROUTE, level, new Date(sinceMs).toISOString()) as { n: number }).n;
    const lastSuccessAt = (
      db
        .prepare(`SELECT MAX(created_at) AS at FROM api_activity WHERE route = ? AND level = 'success'`)
        .get(SYNC_ROUTE) as { at: string | null }
    ).at;

    const ok1h = count("success", now - 60 * 60 * 1000);
    const err1h = count("error", now - 60 * 60 * 1000);
    const ok24h = count("success", now - 24 * 60 * 60 * 1000);
    const err24h = count("error", now - 24 * 60 * 60 * 1000);
    const pageCount = Number(db.pragma("page_count", { simple: true }));
    const pageSize = Number(db.pragma("page_size", { simple: true }));

    const ageMin = lastSuccessAt ? Math.max(0, Math.floor((now - Date.parse(lastSuccessAt)) / 60_000)) : null;
    const errorRate1h = rate(err1h, ok1h + err1h);
    const reasons: string[] = [];
    if (ageMin == null) {
      reasons.push("no successful sync recorded");
    } else if (ageMin > thresholds.syncStaleMinutes) {
      reasons.push(`last successful sync ${ageMin} min ago (limit ${thresholds.syncStaleMinutes})`);
    }
    if (
      errorRate1h != null &&
      ok1h + err1h >= thresholds.errorRateMinRequests &&
      errorRate1h > thresholds.errorRateThreshold
    ) {
      reasons.push(
        `sync error rate ${(errorRate1h * 100).toFixed(1)}% over the last hour (${err1h}/${ok1h + err1h}, limit ${(
          thresholds.errorRateThreshold * 100
        ).toFixed(0)}%)`,
      );
    }

    return {
      status: reasons.length > 0 ? "degraded" : "ok",
      checks: {
        db: "ok",
        lastSuccessfulSyncAgeMin: ageMin,
        errorRate1h,
        errorRate24h: rate(err24h, ok24h + err24h),
        dbSizeBytes: Number.isFinite(pageCount * pageSize) ? pageCount * pageSize : null,
      },
      reasons,
      checkedAt,
    };
  } catch {
    return {
      status: "down",
      checks: {
        db: "error",
        lastSuccessfulSyncAgeMin: null,
        errorRate1h: null,
        errorRate24h: null,
        dbSizeBytes: null,
      },
      reasons: ["database unreadable"],
      checkedAt,
    };
  }
}
