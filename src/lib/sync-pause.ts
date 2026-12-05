import { statSync } from "node:fs";

/** A pause flag older than this is ignored, so a crashed updater cannot block syncs for good. */
export const SYNC_PAUSE_MAX_AGE_MS = 30 * 60 * 1000;
/** Retry-After (seconds) sent with the 503 while syncs are paused. */
export const SYNC_PAUSE_RETRY_AFTER_SECONDS = 300;

/**
 * True while scripts/auto-update.sh has paused syncs: the file named by SYNC_PAUSE_FILE
 * exists and was written (or touched) less than 30 minutes ago. The updater sets it
 * before stopping the app and removes it once an update is committed or rolled back, so
 * nothing written to a release that is then rolled back is lost.
 *
 * SYNC_PAUSE_FILE unset (the default) turns the gate off. Any error reading the file
 * counts as "not paused": the gate must never block syncs because of a broken flag.
 */
export function isSyncPaused(now: number = Date.now()): boolean {
  const file = process.env.SYNC_PAUSE_FILE?.trim();
  if (!file) return false;
  try {
    const age = now - statSync(file).mtimeMs;
    // A small negative age is clock granularity; a flag far in the future is ignored.
    return age > -5_000 && age < SYNC_PAUSE_MAX_AGE_MS;
  } catch {
    return false;
  }
}
