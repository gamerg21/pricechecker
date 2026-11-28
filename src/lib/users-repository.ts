import { createHash } from "node:crypto";
import db from "@/lib/db";

type UserRow = {
  id: string;
  username: string;
  password_hash: string;
  created_at: string;
};

const findByUsernameStmt = db.prepare(
  "SELECT * FROM users WHERE username = ? LIMIT 1",
);

const listStmt = db.prepare(
  "SELECT id, username, created_at FROM users ORDER BY created_at ASC",
);

const insertStmt = db.prepare(
  "INSERT INTO users (id, username, password_hash, created_at) VALUES (?, ?, ?, ?)",
);

const deleteStmt = db.prepare("DELETE FROM users WHERE username = ?");

export function findUserByUsername(username: string): UserRow | null {
  return (findByUsernameStmt.get(username) as UserRow | undefined) ?? null;
}

export function listUsers(): Pick<UserRow, "id" | "username" | "created_at">[] {
  return listStmt.all() as Pick<UserRow, "id" | "username" | "created_at">[];
}

export function insertUser(
  id: string,
  username: string,
  passwordHash: string,
): void {
  insertStmt.run(id, username, passwordHash, new Date().toISOString());
}

export function deleteUser(username: string): boolean {
  const result = deleteStmt.run(username);
  return result.changes > 0;
}

const countStmt = db.prepare("SELECT COUNT(*) AS n FROM users");

const updatePasswordStmt = db.prepare(
  "UPDATE users SET password_hash = ? WHERE username = ?",
);

export function countUsers(): number {
  return (countStmt.get() as { n: number }).n;
}

export function updateUserPassword(username: string, passwordHash: string): boolean {
  return updatePasswordStmt.run(passwordHash, username).changes > 0;
}

export const USERNAME_PATTERN = /^[A-Za-z0-9._@-]{3,50}$/;
export const MIN_PASSWORD_LENGTH = 8;
export const MAX_PASSWORD_LENGTH = 200;

export type UserSignInStats = {
  lastLoginAt: string | null;
  lastLoginIp: string | null;
  failedLast30d: number;
};

/** Sign-in history per username, derived from the admin login audit rows. */
export function getUserSignInStats(): Map<string, UserSignInStats> {
  const since = new Date(Date.now() - 30 * 24 * 60 * 60 * 1000).toISOString();
  const rows = db
    .prepare(
      `SELECT actor,
              MAX(CASE WHEN outcome = 'login' THEN created_at END) AS last_login_at,
              SUM(CASE WHEN outcome = 'login_failed' AND created_at >= @since THEN 1 ELSE 0 END) AS failed
         FROM api_activity
        WHERE route = '/admin/login' AND actor IS NOT NULL
        GROUP BY actor`,
    )
    .all({ since }) as { actor: string; last_login_at: string | null; failed: number }[];
  const ipStmt = db.prepare(
    `SELECT client_ip FROM api_activity
      WHERE route = '/admin/login' AND outcome = 'login' AND actor = ? AND created_at = ?
      LIMIT 1`,
  );
  const out = new Map<string, UserSignInStats>();
  for (const r of rows) {
    const ip = r.last_login_at
      ? ((ipStmt.get(r.actor, r.last_login_at) as { client_ip: string | null } | undefined)?.client_ip ?? null)
      : null;
    out.set(r.actor, { lastLoginAt: r.last_login_at, lastLoginIp: ip, failedLast30d: r.failed ?? 0 });
  }
  return out;
}

/**
 * Short, non-reversible fingerprint of a user's password hash. Stored in the session
 * token so a password change (or account removal) invalidates existing sessions.
 */
export function passwordFingerprint(passwordHash: string): string {
  return createHash("sha256").update(passwordHash).digest("base64url").slice(0, 16);
}

export const LOGIN_THROTTLE_WINDOW_MS = 15 * 60 * 1000;
export const LOGIN_THROTTLE_MAX_PER_USER = 5;
export const LOGIN_THROTTLE_MAX_PER_IP = 20;

/** Failed admin logins in the throttle window, per attempted username and per client IP. */
export function countRecentLoginFailures(
  username: string,
  clientIp: string | null,
): { byUser: number; byIp: number } {
  const since = new Date(Date.now() - LOGIN_THROTTLE_WINDOW_MS).toISOString();
  const row = db
    .prepare(
      `SELECT
         SUM(CASE WHEN actor = @username THEN 1 ELSE 0 END) AS by_user,
         SUM(CASE WHEN @ip IS NOT NULL AND client_ip = @ip THEN 1 ELSE 0 END) AS by_ip
       FROM api_activity
       WHERE route = '/admin/login' AND level = 'error' AND created_at >= @since
         AND outcome IN ('login_failed', 'login_throttled')`,
    )
    .get({ username, ip: clientIp, since }) as { by_user: number | null; by_ip: number | null };
  return { byUser: row.by_user ?? 0, byIp: row.by_ip ?? 0 };
}
