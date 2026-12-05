import { randomUUID } from "node:crypto";

import db from "@/lib/db";
import { getActivityRetention } from "@/lib/app-settings-repository";

export type ApiActivityLevel = "success" | "error" | "info";

export type ApiActivityRecord = {
  id: string;
  createdAt: string;
  route: string;
  method: string;
  status: number;
  level: ApiActivityLevel;
  message: string;
  detail: Record<string, unknown> | null;
  requestId: string | null;
  durationMs: number | null;
  clientIp: string | null;
  actor: string | null;
  outcome: string | null;
  itemId: string | null;
  barcode: string | null;
  sku: string | null;
  reason: string | null;
  payload: string | null;
};

export type AppendApiActivityInput = {
  route: string;
  method: string;
  status: number;
  level: ApiActivityLevel;
  message: string;
  detail?: Record<string, unknown> | null;
  /** Correlation id (x-request-id or generated). */
  requestId?: string | null;
  durationMs?: number | null;
  clientIp?: string | null;
  /** Admin username for admin actions. */
  actor?: string | null;
  /** Short machine-readable result, e.g. created, updated, rejected, unauthorized. */
  outcome?: string | null;
  /** NetSuite internal id when known. */
  itemId?: string | null;
  barcode?: string | null;
  sku?: string | null;
  /** Human-readable rejection reason, e.g. "missing: barcode (UPC)". */
  reason?: string | null;
  /** Redacted, size-capped request payload (see capturePayload). */
  payload?: string | null;
};

type ActivityRow = {
  id: string;
  created_at: string;
  route: string;
  method: string;
  status: number;
  level: string;
  message: string;
  detail_json: string | null;
  request_id: string | null;
  duration_ms: number | null;
  client_ip: string | null;
  actor: string | null;
  outcome: string | null;
  item_id: string | null;
  barcode: string | null;
  sku: string | null;
  reason: string | null;
  payload_json: string | null;
};

const ALL_COLUMNS = `id, created_at, route, method, status, level, message, detail_json,
  request_id, duration_ms, client_ip, actor, outcome, item_id, barcode, sku, reason, payload_json`;

const insertStmt = db.prepare(`
  INSERT INTO api_activity (${ALL_COLUMNS})
  VALUES (@id, @createdAt, @route, @method, @status, @level, @message, @detailJson,
    @requestId, @durationMs, @clientIp, @actor, @outcome, @itemId, @barcode, @sku, @reason, @payload)
`);

const bumpDailyStmt = db.prepare(`
  INSERT INTO api_activity_daily (day, route, level, count, total_duration_ms)
  VALUES (@day, @route, @level, 1, @durationMs)
  ON CONFLICT(day, route, level) DO UPDATE SET
    count = count + 1,
    total_duration_ms = total_duration_ms + excluded.total_duration_ms
`);

const listRecentStmt = db.prepare(`
  SELECT ${ALL_COLUMNS}
  FROM api_activity
  ORDER BY created_at DESC
  LIMIT ?
`);

function clip(value: string | null | undefined, max: number): string | null {
  if (value == null) return null;
  const s = String(value);
  return s.length > max ? s.slice(0, max) : s;
}

const insertTx = db.transaction((row: Record<string, unknown>) => {
  insertStmt.run(row);
  bumpDailyStmt.run({
    day: String(row.createdAt).slice(0, 10),
    route: row.route,
    level: row.level,
    durationMs: typeof row.durationMs === "number" ? row.durationMs : 0,
  });
});

export function appendApiActivity(input: AppendApiActivityInput): void {
  const id = randomUUID();
  const createdAt = new Date().toISOString();
  const detailJson =
    input.detail != null && Object.keys(input.detail).length > 0
      ? JSON.stringify(input.detail)
      : null;

  insertTx({
    id,
    createdAt,
    route: input.route,
    method: input.method,
    status: input.status,
    level: input.level,
    message: input.message,
    detailJson,
    requestId: clip(input.requestId, 100),
    durationMs:
      input.durationMs != null && Number.isFinite(input.durationMs)
        ? Math.round(input.durationMs)
        : null,
    clientIp: clip(input.clientIp, 64),
    actor: clip(input.actor, 100),
    outcome: clip(input.outcome, 64),
    itemId: clip(input.itemId, 100),
    barcode: clip(input.barcode, 100),
    sku: clip(input.sku, 200),
    reason: clip(input.reason, 500),
    payload: input.payload ?? null,
  });

  schedulePrune();
}

function rowToRecord(row: ActivityRow): ApiActivityRecord {
  let detail: Record<string, unknown> | null = null;
  if (row.detail_json) {
    try {
      detail = JSON.parse(row.detail_json) as Record<string, unknown>;
    } catch {
      detail = null;
    }
  }
  return {
    id: row.id,
    createdAt: row.created_at,
    route: row.route,
    method: row.method,
    status: row.status,
    level: row.level as ApiActivityLevel,
    message: row.message,
    detail,
    requestId: row.request_id,
    durationMs: row.duration_ms,
    clientIp: row.client_ip,
    actor: row.actor,
    outcome: row.outcome,
    itemId: row.item_id,
    barcode: row.barcode,
    sku: row.sku,
    reason: row.reason,
    payload: row.payload_json,
  };
}

export function listRecentApiActivity(limit = 100): ApiActivityRecord[] {
  const safeLimit = Math.max(1, Math.min(limit, 500));
  return (listRecentStmt.all(safeLimit) as ActivityRow[]).map(rowToRecord);
}

// --- Filtered listing ---------------------------------------------------------

export type ActivityFilters = {
  level?: string | null;
  route?: string | null;
  /** Exact status ("400") or class ("2xx", "4xx", "5xx"). */
  status?: string | null;
  /** Inclusive UTC dates, YYYY-MM-DD. */
  from?: string | null;
  to?: string | null;
  /** Free text over message / item id / sku / barcode / request id. */
  q?: string | null;
};

const DATE_ONLY = /^\d{4}-\d{2}-\d{2}$/;

function escapeLike(raw: string): string {
  return raw.replace(/\\/g, "\\\\").replace(/%/g, "\\%").replace(/_/g, "\\_");
}

function nextDayIso(date: string): string {
  const d = new Date(`${date}T00:00:00.000Z`);
  d.setUTCDate(d.getUTCDate() + 1);
  return d.toISOString();
}

function buildWhere(filters: ActivityFilters): { sql: string; params: Record<string, unknown> } {
  const clauses: string[] = [];
  const params: Record<string, unknown> = {};

  if (filters.level && ["success", "error", "info"].includes(filters.level)) {
    clauses.push("level = @level");
    params.level = filters.level;
  }
  if (filters.route) {
    clauses.push("route = @route");
    params.route = filters.route;
  }
  const status = filters.status?.trim().toLowerCase();
  if (status) {
    const cls = /^([1-5])xx$/.exec(status);
    if (cls) {
      clauses.push("status >= @statusLo AND status < @statusHi");
      params.statusLo = Number(cls[1]) * 100;
      params.statusHi = Number(cls[1]) * 100 + 100;
    } else if (/^\d{3}$/.test(status)) {
      clauses.push("status = @status");
      params.status = Number(status);
    }
  }
  if (filters.from && DATE_ONLY.test(filters.from)) {
    clauses.push("created_at >= @from");
    params.from = `${filters.from}T00:00:00.000Z`;
  }
  if (filters.to && DATE_ONLY.test(filters.to)) {
    clauses.push("created_at < @to");
    params.to = nextDayIso(filters.to);
  }
  const q = filters.q?.trim();
  if (q) {
    clauses.push(`(
      item_id = @q OR barcode = @q OR sku = @q OR request_id = @q
      OR message LIKE @pat ESCAPE '\\'
      OR item_id LIKE @pat ESCAPE '\\'
      OR sku LIKE @pat ESCAPE '\\'
      OR barcode LIKE @pat ESCAPE '\\'
      OR reason LIKE @pat ESCAPE '\\'
      OR actor LIKE @pat ESCAPE '\\'
    )`);
    params.q = q;
    params.pat = `%${escapeLike(q)}%`;
  }

  return { sql: clauses.length ? `WHERE ${clauses.join(" AND ")}` : "", params };
}

export const ACTIVITY_PAGE_SIZE_MAX = 200;

export function listApiActivityPage(
  filters: ActivityFilters,
  options: { page: number; pageSize: number },
): { rows: ApiActivityRecord[]; total: number; page: number; pageSize: number } {
  const pageSize = Math.max(1, Math.min(Math.floor(options.pageSize), ACTIVITY_PAGE_SIZE_MAX));
  const page = Math.max(1, Math.floor(options.page) || 1);
  const { sql, params } = buildWhere(filters);
  const total = (
    db.prepare(`SELECT COUNT(*) AS c FROM api_activity ${sql}`).get(params) as { c: number }
  ).c;
  const rows = db
    .prepare(
      `SELECT ${ALL_COLUMNS} FROM api_activity ${sql}
       ORDER BY created_at DESC, id DESC
       LIMIT @limit OFFSET @offset`,
    )
    .all({ ...params, limit: pageSize, offset: (page - 1) * pageSize }) as ActivityRow[];
  return { rows: rows.map(rowToRecord), total, page, pageSize };
}

/**
 * One keyset page of rows matching filters (newest first), for CSV export.
 * Each call runs to completion, so no statement iterator is held open across
 * awaits (an open better-sqlite3 iterator would block sync writes on this connection).
 */
export function listApiActivityChunk(
  filters: ActivityFilters,
  after: { createdAt: string; id: string } | null,
  limit: number,
): ApiActivityRecord[] {
  const { sql, params } = buildWhere(filters);
  const keyset = after ? "(created_at < @afterAt OR (created_at = @afterAt AND id < @afterId))" : "";
  const where = keyset ? (sql ? `${sql} AND ${keyset}` : `WHERE ${keyset}`) : sql;
  const rows = db
    .prepare(
      `SELECT ${ALL_COLUMNS} FROM api_activity ${where}
       ORDER BY created_at DESC, id DESC LIMIT @limit`,
    )
    .all({
      ...params,
      ...(after ? { afterAt: after.createdAt, afterId: after.id } : {}),
      limit: Math.max(1, Math.min(limit, 5_000)),
    }) as ActivityRow[];
  return rows.map(rowToRecord);
}

export function listActivityRoutes(): string[] {
  // Daily rollup is tiny and covers every route ever seen.
  return (
    db.prepare(`SELECT DISTINCT route FROM api_activity_daily ORDER BY route`).all() as {
      route: string;
    }[]
  ).map((r) => r.route);
}

// --- Dashboard health -----------------------------------------------------------

const countSinceStmt = db.prepare(`
  SELECT COUNT(*) AS c FROM api_activity
  WHERE route = @route AND level = @level AND created_at >= @since
`);
const lastAtStmt = db.prepare(`
  SELECT MAX(created_at) AS at FROM api_activity WHERE route = @route AND level = @level
`);
const dailySeriesStmt = db.prepare(`
  SELECT day, level, count FROM api_activity_daily
  WHERE route = @route AND day >= @fromDay
`);

export type DailyPoint = { day: string; success: number; error: number; info: number };

export function getRouteHealth(route: string, days = 14) {
  const since = new Date(Date.now() - 24 * 60 * 60 * 1000).toISOString();
  const count = (level: ApiActivityLevel) =>
    (countSinceStmt.get({ route, level, since }) as { c: number }).c;
  const ok24h = count("success");
  const error24h = count("error");
  const lastSuccessAt =
    (lastAtStmt.get({ route, level: "success" }) as { at: string | null }).at ?? null;
  const lastErrorAt =
    (lastAtStmt.get({ route, level: "error" }) as { at: string | null }).at ?? null;

  const today = new Date();
  const dayKeys: string[] = [];
  for (let i = days - 1; i >= 0; i--) {
    const d = new Date(Date.UTC(today.getUTCFullYear(), today.getUTCMonth(), today.getUTCDate() - i));
    dayKeys.push(d.toISOString().slice(0, 10));
  }
  const byDay = new Map<string, DailyPoint>(
    dayKeys.map((day) => [day, { day, success: 0, error: 0, info: 0 }]),
  );
  for (const row of dailySeriesStmt.all({ route, fromDay: dayKeys[0] }) as {
    day: string;
    level: string;
    count: number;
  }[]) {
    const point = byDay.get(row.day);
    if (!point) continue;
    if (row.level === "success" || row.level === "error" || row.level === "info") {
      point[row.level] += row.count;
    }
  }

  return {
    ok24h,
    error24h,
    errorRate24h: ok24h + error24h > 0 ? error24h / (ok24h + error24h) : 0,
    lastSuccessAt,
    lastErrorAt,
    msSinceLastSuccess: lastSuccessAt ? Date.now() - Date.parse(lastSuccessAt) : null,
    daily: dayKeys.map((d) => byDay.get(d)!),
  };
}

// --- Sync error grouping ---------------------------------------------------------

export type SyncErrorGroup = {
  itemId: string;
  count: number;
  firstSeen: string;
  lastSeen: string;
  latestReason: string | null;
  latestMessage: string | null;
  latestStatus: number | null;
  latestActivityId: string | null;
  barcode: string | null;
  sku: string | null;
  inCatalog: boolean;
  catalogName: string | null;
  lastSuccessAt: string | null;
};

export function listSyncErrorGroups(options: {
  route: string;
  sinceIso: string;
  q?: string | null;
  unresolvedOnly?: boolean;
  limit: number;
  offset: number;
}): { groups: SyncErrorGroup[]; total: number } {
  const params: Record<string, unknown> = {
    route: options.route,
    since: options.sinceIso,
    unresolved: options.unresolvedOnly ? 1 : 0,
    q: options.q?.trim() || null,
    limit: Math.max(1, Math.min(options.limit, 200)),
    offset: Math.max(0, options.offset),
  };
  // level+created_at index narrows to error rows in the window; grouping is over
  // a small set (~tens of rejects per day).
  const base = `
    WITH grouped AS (
      SELECT item_id, COUNT(*) AS cnt, MIN(created_at) AS first_seen, MAX(created_at) AS last_seen
      FROM api_activity
      WHERE level = 'error' AND created_at >= @since AND route = @route AND item_id IS NOT NULL
        AND (@q IS NULL OR item_id = @q OR barcode = @q OR sku = @q)
      GROUP BY item_id
    )`;
  const filter = `WHERE (@unresolved = 0 OR p.id IS NULL)`;

  const total = (
    db
      .prepare(`${base} SELECT COUNT(*) AS c FROM grouped g LEFT JOIN products p ON p.id = g.item_id ${filter}`)
      .get(params) as { c: number }
  ).c;

  const rows = db
    .prepare(
      `${base}
      SELECT g.item_id, g.cnt, g.first_seen, g.last_seen,
        l.id AS latest_id, l.reason AS latest_reason, l.message AS latest_message,
        l.status AS latest_status, l.barcode, l.sku,
        p.id AS product_id, p.name AS product_name,
        (SELECT MAX(s.created_at) FROM api_activity s
          WHERE s.item_id = g.item_id AND s.level = 'success' AND s.route = @route) AS last_success_at
      FROM grouped g
      LEFT JOIN api_activity l ON l.id = (
        SELECT a.id FROM api_activity a
        WHERE a.item_id = g.item_id AND a.level = 'error' AND a.route = @route
        ORDER BY a.created_at DESC LIMIT 1
      )
      LEFT JOIN products p ON p.id = g.item_id
      ${filter}
      ORDER BY g.last_seen DESC
      LIMIT @limit OFFSET @offset`,
    )
    .all(params) as {
    item_id: string;
    cnt: number;
    first_seen: string;
    last_seen: string;
    latest_id: string | null;
    latest_reason: string | null;
    latest_message: string | null;
    latest_status: number | null;
    barcode: string | null;
    sku: string | null;
    product_id: string | null;
    product_name: string | null;
    last_success_at: string | null;
  }[];

  return {
    total,
    groups: rows.map((r) => ({
      itemId: r.item_id,
      count: r.cnt,
      firstSeen: r.first_seen,
      lastSeen: r.last_seen,
      latestReason: r.latest_reason,
      latestMessage: r.latest_message,
      latestStatus: r.latest_status,
      latestActivityId: r.latest_id,
      barcode: r.barcode,
      sku: r.sku,
      inCatalog: r.product_id != null,
      catalogName: r.product_name,
      lastSuccessAt: r.last_success_at,
    })),
  };
}

/** Rejected sync calls in the window that carried no item id (e.g. invalid JSON, bad key). */
export function countUnattributedSyncErrors(route: string, sinceIso: string): number {
  return (
    db
      .prepare(
        `SELECT COUNT(*) AS c FROM api_activity
         WHERE level = 'error' AND created_at >= @since AND route = @route AND item_id IS NULL`,
      )
      .get({ route, since: sinceIso }) as { c: number }
  ).c;
}

// --- Retention --------------------------------------------------------------------

const PRUNE_BATCH_SIZE = 1_000;
const PRUNE_INTERVAL_MS = 60 * 60 * 1000;
/** When a run hits its time budget with rows left, try again soon instead of in an hour. */
const PRUNE_BACKLOG_RETRY_MS = 30 * 1000;
const PRUNE_TIME_BUDGET_MS = 200;
/** Don't prune right at startup; let the process settle first. */
let nextPruneAt = Date.now() + 60 * 1000;
let pruneScheduled = false;

/**
 * Rows with an admin actor (sign-ins, user changes, settings, imports) are an audit
 * trail: they are kept at least this long regardless of the retention settings.
 * Failed/throttled/rejected sign-ins are excluded: their actor is whatever username the
 * client typed, so they follow the normal error retention instead.
 */
export const ADMIN_AUDIT_MIN_RETENTION_DAYS = 365;

/**
 * How long admin-actor (audit) rows are actually kept: the audit floor, or longer
 * when either retention setting is longer. pruneApiActivity uses the same bound.
 */
export function adminAuditRetentionDays(retention: { successDays: number; errorDays: number }): number {
  return Math.max(ADMIN_AUDIT_MIN_RETENTION_DAYS, retention.successDays, retention.errorDays);
}

const deleteNonErrorBatchStmt = db.prepare(`
  DELETE FROM api_activity WHERE rowid IN (
    SELECT rowid FROM api_activity
    WHERE created_at < @cutoff AND level <> 'error'
      AND (actor IS NULL OR outcome IN ('login_failed', 'login_throttled', 'login_rejected') OR created_at < @auditCutoff)
    ORDER BY created_at
    LIMIT @limit
  )
`);
const deleteErrorBatchStmt = db.prepare(`
  DELETE FROM api_activity WHERE rowid IN (
    SELECT rowid FROM api_activity
    WHERE level = 'error' AND created_at < @cutoff
      AND (actor IS NULL OR outcome IN ('login_failed', 'login_throttled', 'login_rejected') OR created_at < @auditCutoff)
    LIMIT @limit
  )
`);

export type PruneResult = {
  deletedNonError: number;
  deletedError: number;
  backlogRemaining: boolean;
  successCutoff: string;
  errorCutoff: string;
  elapsedMs: number;
};

/**
 * Delete expired rows in small batches (each batch its own short transaction so
 * sync writes are never blocked for long). Stops when nothing is left or the time
 * budget is spent. Never VACUUMs: freed pages are reused by new rows.
 * Daily rollups in api_activity_daily are kept.
 */
export function pruneApiActivity(timeBudgetMs = PRUNE_TIME_BUDGET_MS): PruneResult {
  const started = Date.now();
  const retention = getActivityRetention();
  const dayMs = 24 * 60 * 60 * 1000;
  const successCutoff = new Date(started - retention.successDays * dayMs).toISOString();
  const errorCutoff = new Date(started - retention.errorDays * dayMs).toISOString();
  const auditCutoff = new Date(started - adminAuditRetentionDays(retention) * dayMs).toISOString();

  let deletedNonError = 0;
  let deletedError = 0;
  let nonErrorDone = false;
  let errorDone = false;

  while (Date.now() - started < timeBudgetMs && !(nonErrorDone && errorDone)) {
    if (!nonErrorDone) {
      const n = deleteNonErrorBatchStmt.run({ cutoff: successCutoff, auditCutoff, limit: PRUNE_BATCH_SIZE }).changes;
      deletedNonError += n;
      if (n < PRUNE_BATCH_SIZE) nonErrorDone = true;
    }
    if (!errorDone) {
      const n = deleteErrorBatchStmt.run({ cutoff: errorCutoff, auditCutoff, limit: PRUNE_BATCH_SIZE }).changes;
      deletedError += n;
      if (n < PRUNE_BATCH_SIZE) errorDone = true;
    }
  }

  return {
    deletedNonError,
    deletedError,
    backlogRemaining: !(nonErrorDone && errorDone),
    successCutoff,
    errorCutoff,
    elapsedMs: Date.now() - started,
  };
}

let lastPrune: (PruneResult & { at: string }) | null = null;

export function getLastPruneResult() {
  return lastPrune;
}

/** Run a prune after the current request finishes, at most once per interval. */
function schedulePrune() {
  if (pruneScheduled || Date.now() < nextPruneAt) return;
  pruneScheduled = true;
  setImmediate(() => {
    try {
      const result = pruneApiActivity();
      lastPrune = { ...result, at: new Date().toISOString() };
      nextPruneAt = Date.now() + (result.backlogRemaining ? PRUNE_BACKLOG_RETRY_MS : PRUNE_INTERVAL_MS);
    } catch {
      nextPruneAt = Date.now() + PRUNE_INTERVAL_MS;
    } finally {
      pruneScheduled = false;
    }
  });
}

/** Manual prune from the admin UI: larger budget, records the result. */
export function pruneApiActivityNow(): PruneResult {
  const result = pruneApiActivity(5_000);
  lastPrune = { ...result, at: new Date().toISOString() };
  nextPruneAt = Date.now() + (result.backlogRemaining ? PRUNE_BACKLOG_RETRY_MS : PRUNE_INTERVAL_MS);
  return result;
}

export function getActivityStorageStats(): { rowCount: number; oldestAt: string | null } {
  const rowCount = (db.prepare(`SELECT COUNT(*) AS c FROM api_activity`).get() as { c: number }).c;
  const oldestAt =
    (db.prepare(`SELECT MIN(created_at) AS at FROM api_activity`).get() as { at: string | null })
      .at ?? null;
  return { rowCount, oldestAt };
}
