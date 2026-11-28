import db from "@/lib/db";

const SCREENSAVER_ENABLED_KEY = "kioskScreensaverEnabled";
const KIOSK_IDLE_RESET_MS_KEY = "kioskIdleResetMs";
const KIOSK_BALLOONS_ENABLED_KEY = "kioskBalloonsEnabled";
const KIOSK_SCREENSAVER_IMAGE_UPLOADED_AT_KEY = "kioskScreensaverImageUploadedAt";
const DEFAULT_KIOSK_IDLE_RESET_MS = 120_000;

type SettingRow = {
  value: string;
};

const getSettingStmt = db.prepare(
  `SELECT value FROM app_settings WHERE key = ?`,
);

const upsertSettingStmt = db.prepare(`
  INSERT INTO app_settings (key, value)
  VALUES (?, ?)
  ON CONFLICT(key) DO UPDATE SET value = excluded.value
`);

export function isKioskScreensaverEnabled(): boolean {
  const row = getSettingStmt.get(SCREENSAVER_ENABLED_KEY) as SettingRow | undefined;
  if (!row) {
    return true;
  }

  return row.value === "true";
}

export function setKioskScreensaverEnabled(enabled: boolean): void {
  upsertSettingStmt.run(SCREENSAVER_ENABLED_KEY, enabled ? "true" : "false");
}

export function getKioskIdleResetMs(): number {
  const row = getSettingStmt.get(KIOSK_IDLE_RESET_MS_KEY) as SettingRow | undefined;
  if (!row) {
    return DEFAULT_KIOSK_IDLE_RESET_MS;
  }

  const parsed = Number.parseInt(row.value, 10);
  if (!Number.isFinite(parsed) || parsed < 5_000) {
    return DEFAULT_KIOSK_IDLE_RESET_MS;
  }

  return parsed;
}

export function setKioskIdleResetMs(idleResetMs: number): void {
  upsertSettingStmt.run(KIOSK_IDLE_RESET_MS_KEY, String(idleResetMs));
}

export function isKioskBalloonsEnabled(): boolean {
  const row = getSettingStmt.get(KIOSK_BALLOONS_ENABLED_KEY) as SettingRow | undefined;
  if (!row) {
    return true;
  }

  return row.value === "true";
}

export function setKioskBalloonsEnabled(enabled: boolean): void {
  upsertSettingStmt.run(KIOSK_BALLOONS_ENABLED_KEY, enabled ? "true" : "false");
}

export function getKioskScreensaverImageUploadedAt(): number {
  const row = getSettingStmt.get(KIOSK_SCREENSAVER_IMAGE_UPLOADED_AT_KEY) as
    | SettingRow
    | undefined;
  if (!row) {
    return 0;
  }

  const parsed = Number.parseInt(row.value, 10);
  return Number.isFinite(parsed) ? parsed : 0;
}

export function setKioskScreensaverImageUploadedAt(uploadedAt: number): void {
  upsertSettingStmt.run(
    KIOSK_SCREENSAVER_IMAGE_UPLOADED_AT_KEY,
    String(uploadedAt),
  );
}

// --- Activity log retention -------------------------------------------------

const ACTIVITY_RETENTION_SUCCESS_DAYS_KEY = "activityRetentionSuccessDays";
const ACTIVITY_RETENTION_ERROR_DAYS_KEY = "activityRetentionErrorDays";
export const DEFAULT_ACTIVITY_RETENTION_SUCCESS_DAYS = 30;
export const DEFAULT_ACTIVITY_RETENTION_ERROR_DAYS = 180;
export const MIN_ACTIVITY_RETENTION_DAYS = 1;
export const MAX_ACTIVITY_RETENTION_DAYS = 3650;

export type ActivityRetention = {
  successDays: number;
  errorDays: number;
  /** Where each value came from, for display in the admin UI. */
  source: { successDays: "setting" | "env" | "default"; errorDays: "setting" | "env" | "default" };
};

function parseRetentionDays(raw: string | null | undefined): number | null {
  if (raw == null || raw.trim() === "") return null;
  const n = Number.parseInt(raw, 10);
  if (!Number.isFinite(n)) return null;
  if (n < MIN_ACTIVITY_RETENTION_DAYS || n > MAX_ACTIVITY_RETENTION_DAYS) return null;
  return n;
}

function resolveRetention(
  key: string,
  envName: string,
  fallback: number,
): { days: number; source: "setting" | "env" | "default" } {
  const row = getSettingStmt.get(key) as SettingRow | undefined;
  const fromSetting = parseRetentionDays(row?.value);
  if (fromSetting != null) return { days: fromSetting, source: "setting" };
  const fromEnv = parseRetentionDays(process.env[envName]);
  if (fromEnv != null) return { days: fromEnv, source: "env" };
  return { days: fallback, source: "default" };
}

/**
 * Retention for api_activity rows. Precedence: admin setting > env var > default.
 * Env: ACTIVITY_RETENTION_SUCCESS_DAYS, ACTIVITY_RETENTION_ERROR_DAYS.
 */
export function getActivityRetention(): ActivityRetention {
  const success = resolveRetention(
    ACTIVITY_RETENTION_SUCCESS_DAYS_KEY,
    "ACTIVITY_RETENTION_SUCCESS_DAYS",
    DEFAULT_ACTIVITY_RETENTION_SUCCESS_DAYS,
  );
  const error = resolveRetention(
    ACTIVITY_RETENTION_ERROR_DAYS_KEY,
    "ACTIVITY_RETENTION_ERROR_DAYS",
    DEFAULT_ACTIVITY_RETENTION_ERROR_DAYS,
  );
  return {
    successDays: success.days,
    errorDays: error.days,
    source: { successDays: success.source, errorDays: error.source },
  };
}

export function setActivityRetention(successDays: number, errorDays: number): void {
  upsertSettingStmt.run(ACTIVITY_RETENTION_SUCCESS_DAYS_KEY, String(successDays));
  upsertSettingStmt.run(ACTIVITY_RETENTION_ERROR_DAYS_KEY, String(errorDays));
}
