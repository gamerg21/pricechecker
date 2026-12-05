import { statSync } from "node:fs";
import { dirname, join } from "node:path";

/** A pause flag older than this is ignored, so a crashed updater cannot block syncs for good. */
export const SYNC_PAUSE_MAX_AGE_MS = 30 * 60 * 1000;
/** Retry-After (seconds) sent with the 503 while syncs are paused. */
export const SYNC_PAUSE_RETRY_AFTER_SECONDS = 300;

function exists(path: string): boolean {
  try {
    statSync(path);
    return true;
  } catch {
    return false;
  }
}

export type SyncGateConfig = {
  /** False when SYNC_PAUSE_FILE is unset: syncs are never paused. */
  enabled: boolean;
  /** Resolved path of the pause flag (SYNC_PAUSE_FILE), or null. */
  flag: string | null;
  /** Resolved path of the switch journal (SYNC_PAUSE_JOURNAL or its default), or null. */
  journal: string | null;
};

/**
 * The gate's effective settings, as this process resolved them from its environment
 * (unit Environment= and EnvironmentFile= alike). /api/health reports them so
 * scripts/auto-update.sh can check, before it switches, that the running app would
 * honour its pause. Paths only; nothing secret.
 */
export function getSyncGateConfig(): SyncGateConfig {
  const flag = process.env.SYNC_PAUSE_FILE?.trim();
  if (!flag) return { enabled: false, flag: null, journal: null };
  const journal = process.env.SYNC_PAUSE_JOURNAL?.trim() || join(dirname(flag), "switch-in-progress");
  return { enabled: true, flag, journal };
}

/**
 * True while scripts/auto-update.sh has paused syncs:
 *  - its switch journal exists (SYNC_PAUSE_JOURNAL, default `switch-in-progress` next to
 *    SYNC_PAUSE_FILE), whatever its age: a switch that is not resolved yet may still be
 *    rolled back, database included, and a sync accepted now would be lost; or
 *  - the file named by SYNC_PAUSE_FILE exists and was written (or touched) less than
 *    30 minutes ago.
 * The updater sets the flag before stopping the app; it removes it, and then the journal,
 * once an update is committed or rolled back.
 *
 * SYNC_PAUSE_FILE unset (the default) turns the gate off. Any error reading the flag
 * counts as "not paused"; only an existing journal pauses without a fresh flag.
 */
export function isSyncPaused(now: number = Date.now()): boolean {
  const { enabled, flag: file, journal } = getSyncGateConfig();
  if (!enabled || !file || !journal) return false;
  if (exists(journal)) return true;
  try {
    const age = now - statSync(file).mtimeMs;
    // A small negative age is clock granularity; a flag far in the future is ignored.
    return age > -5_000 && age < SYNC_PAUSE_MAX_AGE_MS;
  } catch {
    return false;
  }
}
