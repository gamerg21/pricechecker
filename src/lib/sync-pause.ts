import { createHash } from "node:crypto";
import { statSync } from "node:fs";
import { dirname, join } from "node:path";

/** A pause flag older than this is ignored, so a crashed updater cannot block syncs for good. */
export const SYNC_PAUSE_MAX_AGE_MS = 30 * 60 * 1000;
/** Retry-After (seconds) sent with the 503 while syncs are paused. */
export const SYNC_PAUSE_RETRY_AFTER_SECONDS = 300;

type PathState = { exists: true; mtimeMs: number } | { exists: false } | { error: true };

/** Only "no such file" means absent; any other error (EACCES, EIO, ...) is reported as such. */
function pathState(path: string): PathState {
  try {
    return { exists: true, mtimeMs: statSync(path).mtimeMs };
  } catch (e) {
    if ((e as NodeJS.ErrnoException)?.code === "ENOENT") return { exists: false };
    return { error: true };
  }
}

type GatePaths = { flag: string; journal: string } | null;

function gatePaths(): GatePaths {
  const flag = process.env.SYNC_PAUSE_FILE?.trim();
  if (!flag) return null;
  const journal = process.env.SYNC_PAUSE_JOURNAL?.trim() || join(dirname(flag), "switch-in-progress");
  return { flag, journal };
}

/**
 * sha256 (hex) of "<flag path>\n<journal path>": lets scripts/auto-update.sh check that
 * this process watches the files it writes without /api/health showing the paths.
 */
export function syncGatePathsHash(flag: string, journal: string): string {
  return createHash("sha256").update(`${flag}\n${journal}`).digest("hex");
}

export type SyncGateReport = {
  /** False when SYNC_PAUSE_FILE is unset: syncs are never paused. */
  enabled: boolean;
  /** Whether a sync arriving now would be refused (isSyncPaused()). */
  paused: boolean;
  /** syncGatePathsHash of the resolved flag and journal paths; null when disabled. */
  pathsSha256: string | null;
};

/**
 * The gate as this process resolved it from its environment (unit Environment= and
 * EnvironmentFile= alike) and its effect right now. /api/health reports it so
 * scripts/auto-update.sh can check, before it switches, that the running app would honour
 * its pause, and, while it verifies a new release, that the release is honouring it.
 * Booleans and a hash only: no paths.
 */
export function getSyncGateReport(now: number = Date.now()): SyncGateReport {
  const paths = gatePaths();
  if (!paths) return { enabled: false, paused: false, pathsSha256: null };
  return { enabled: true, paused: isSyncPaused(now), pathsSha256: syncGatePathsHash(paths.flag, paths.journal) };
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
 * SYNC_PAUSE_FILE unset (the default) turns the gate off. It fails closed: when the journal
 * or the flag cannot be checked (any error but "no such file", e.g. EACCES), syncs are
 * paused.
 */
export function isSyncPaused(now: number = Date.now()): boolean {
  const paths = gatePaths();
  if (!paths) return false;
  const journal = pathState(paths.journal);
  if (!("exists" in journal) || journal.exists) return true;
  const flag = pathState(paths.flag);
  if (!("exists" in flag)) return true;
  if (!flag.exists) return false;
  const age = now - flag.mtimeMs;
  // A small negative age is clock granularity; a flag far in the future is ignored.
  return age > -5_000 && age < SYNC_PAUSE_MAX_AGE_MS;
}
