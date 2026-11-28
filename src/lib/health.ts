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
    /**
     * Share of sync calls in the window that failed (0..1); null when there were none.
     * Rejected source records (outcome 'rejected') and unauthorized calls (401) are
     * left out of both counts: they are bad data or a bad key, not the app failing.
     */
    errorRate1h: number | null;
    errorRate24h: number | null;
    dbSizeBytes: number | null;
  };
  /**
   * Short human-readable reasons for a non-ok status. May also hold an informational
   * entry (unauthorized attempts in the last hour) while the status is still ok.
   */
  reasons: string[];
  checkedAt: string;
};

export type HealthThresholds = {
  syncStaleMinutes: number;
  errorRateThreshold: number;
  errorRateMinRequests: number;
  /** Unauthorized sync attempts per hour above which the status degrades. */
  unauthorizedThreshold: number;
  rejectedRateThreshold: number;
};

function envNumber(name: string, fallback: number, min: number, max: number): number {
  const raw = process.env[name]?.trim();
  if (!raw) return fallback;
  const n = Number(raw);
  return Number.isFinite(n) && n >= min && n <= max ? n : fallback;
}

/**
 * Thresholds from env: HEALTH_SYNC_STALE_MINUTES, HEALTH_ERROR_RATE_THRESHOLD,
 * HEALTH_ERROR_RATE_MIN_REQUESTS, HEALTH_UNAUTHORIZED_THRESHOLD.
 */
export function getHealthThresholds(): HealthThresholds {
  return {
    // A day: the sync is a delta, so quiet nights and weekends send nothing.
    syncStaleMinutes: envNumber("HEALTH_SYNC_STALE_MINUTES", 1440, 1, 525_600),
    errorRateThreshold: envNumber("HEALTH_ERROR_RATE_THRESHOLD", 0.2, 0, 1),
    errorRateMinRequests: Math.floor(envNumber("HEALTH_ERROR_RATE_MIN_REQUESTS", 20, 1, 1_000_000)),
    unauthorizedThreshold: Math.floor(envNumber("HEALTH_UNAUTHORIZED_THRESHOLD", 100, 0, 1_000_000)),
    // Share of sync calls in the last hour rejected as unusable records (e.g. a renamed
    // NetSuite field makes every record "missing UPC"). Not app errors, but a mapping
    // break would otherwise stay invisible until the freshness limit.
    rejectedRateThreshold: envNumber("HEALTH_REJECTED_RATE_THRESHOLD", 0.5, 0, 1),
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

    // All of these use idx_api_activity_route_level_created; the outcome/status
    // conditions filter the (small) matching range.
    const successStmt = db.prepare(
      `SELECT COUNT(*) AS n FROM api_activity
       WHERE route = ? AND level = 'success' AND created_at >= ?`,
    );
    // Rejected source records and unauthorized calls are not app failures.
    const errorStmt = db.prepare(
      `SELECT COUNT(*) AS n FROM api_activity
       WHERE route = ? AND level = 'error' AND created_at >= ?
         AND COALESCE(outcome, '') NOT IN ('rejected', 'unauthorized') AND status <> 401`,
    );
    const rejectedStmt = db.prepare(
      `SELECT COUNT(*) AS n FROM api_activity
       WHERE route = ? AND level = 'error' AND created_at >= ? AND outcome = 'rejected'`,
    );
    const unauthorizedStmt = db.prepare(
      `SELECT COUNT(*) AS n FROM api_activity
       WHERE route = ? AND level = 'error' AND created_at >= ?
         AND (outcome = 'unauthorized' OR status = 401)`,
    );
    const count = (stmt: typeof successStmt, sinceMs: number) =>
      (stmt.get(SYNC_ROUTE, new Date(sinceMs).toISOString()) as { n: number }).n;
    // Freshness is the last 200 response of any kind, even one whose records were all
    // skipped as stale. That is deliberate: it proves Celigo is still calling with a
    // valid key, which is what this check is for.
    const lastSuccessAt = (
      db
        .prepare(`SELECT MAX(created_at) AS at FROM api_activity WHERE route = ? AND level = 'success'`)
        .get(SYNC_ROUTE) as { at: string | null }
    ).at;

    const hourAgo = now - 60 * 60 * 1000;
    const dayAgo = now - 24 * 60 * 60 * 1000;
    const ok1h = count(successStmt, hourAgo);
    const err1h = count(errorStmt, hourAgo);
    const ok24h = count(successStmt, dayAgo);
    const err24h = count(errorStmt, dayAgo);
    const unauthorized1h = count(unauthorizedStmt, hourAgo);
    const rejected1h = count(rejectedStmt, hourAgo);
    const pageCount = Number(db.pragma("page_count", { simple: true }));
    const pageSize = Number(db.pragma("page_size", { simple: true }));

    const ageMin = lastSuccessAt ? Math.max(0, Math.floor((now - Date.parse(lastSuccessAt)) / 60_000)) : null;
    const errorRate1h = rate(err1h, ok1h + err1h);
    const reasons: string[] = [];
    let degraded = false;
    const degrade = (reason: string) => {
      degraded = true;
      reasons.push(reason);
    };
    if (ageMin == null) {
      degrade("no successful sync recorded");
    } else if (ageMin > thresholds.syncStaleMinutes) {
      degrade(`last successful sync ${ageMin} min ago (limit ${thresholds.syncStaleMinutes})`);
    }
    if (
      errorRate1h != null &&
      ok1h + err1h >= thresholds.errorRateMinRequests &&
      errorRate1h > thresholds.errorRateThreshold
    ) {
      degrade(
        `sync error rate ${(errorRate1h * 100).toFixed(1)}% over the last hour (${err1h}/${ok1h + err1h}, limit ${(
          thresholds.errorRateThreshold * 100
        ).toFixed(0)}%)`,
      );
    }
    const rejectedRate1h = rate(rejected1h, ok1h + rejected1h);
    if (
      rejectedRate1h != null &&
      rejected1h >= thresholds.errorRateMinRequests &&
      rejectedRate1h > thresholds.rejectedRateThreshold
    ) {
      degrade(
        `${rejected1h} of ${ok1h + rejected1h} sync calls rejected as unusable records in the last hour (${(
          rejectedRate1h * 100
        ).toFixed(1)}%, limit ${(thresholds.rejectedRateThreshold * 100).toFixed(0)}%): check the Celigo/NetSuite field mapping`,
      );
    }
    if (unauthorized1h > 0) {
      const text = `${unauthorized1h} unauthorized sync attempt(s) in the last hour`;
      if (unauthorized1h > thresholds.unauthorizedThreshold) {
        degrade(`${text} (limit ${thresholds.unauthorizedThreshold})`);
      } else {
        // Informational only: a few bad-key calls (scanners, a key being rotated).
        reasons.push(text);
      }
    }

    return {
      status: degraded ? "degraded" : "ok",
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
