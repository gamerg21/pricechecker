import NextAuth, { CredentialsSignin } from "next-auth";
import Credentials from "next-auth/providers/credentials";
import bcrypt from "bcryptjs";
import { appendApiActivity } from "@/lib/api-activity-repository";
import { elapsedMs, getRequestMeta } from "@/lib/request-meta";
import {
  countRecentLoginFailures,
  findUserByUsername,
  LOGIN_THROTTLE_MAX_PER_IP,
  LOGIN_THROTTLE_MAX_PER_USER,
  passwordFingerprint,
} from "@/lib/users-repository";
import { authConfig } from "./auth.config";

const LOGIN_ROUTE = "/admin/login";
/** Compared against when the username is unknown, so response time doesn't reveal valid usernames. */
const DUMMY_HASH = bcrypt.hashSync("dummy-password-for-timing", 12);

class LoginThrottled extends CredentialsSignin {
  code = "throttled";
}

/**
 * Sign-in attempts currently being checked, per username and per IP. Failures are
 * only written after bcrypt finishes, so without this, parallel requests would all
 * read the same failure count and each get a password guess. Single process, so an
 * in-memory map is enough.
 */
// Kept on globalThis: the login page's server action and the credentials route can
// be bundled separately, each with its own copy of this module.
const globalForLogin = globalThis as typeof globalThis & { __adminLoginInFlight?: Map<string, number> };
const inFlight = (globalForLogin.__adminLoginInFlight ??= new Map<string, number>());
function reserve(keys: string[]): () => void {
  for (const k of keys) inFlight.set(k, (inFlight.get(k) ?? 0) + 1);
  return () => {
    for (const k of keys) {
      const n = (inFlight.get(k) ?? 1) - 1;
      if (n <= 0) inFlight.delete(k);
      else inFlight.set(k, n);
    }
  };
}

function logLogin(
  meta: ReturnType<typeof getRequestMeta>,
  username: string,
  entry: { status: number; level: "success" | "error"; outcome: string; message: string; reason?: string },
) {
  try {
    appendApiActivity({
      route: LOGIN_ROUTE,
      method: "POST",
      requestId: meta.requestId,
      clientIp: meta.clientIp,
      durationMs: elapsedMs(meta),
      actor: username || null,
      ...entry,
    });
  } catch {
    // best-effort audit
  }
}

export const { handlers, signIn, signOut, auth } = NextAuth({
  ...authConfig,
  providers: [
    Credentials({
      credentials: {
        username: { label: "Username", type: "text" },
        password: { label: "Password", type: "password" },
      },
      // Runs for both the login page and a direct POST to the credentials callback,
      // so throttling and the audit trail cover every sign-in path.
      async authorize(credentials, request) {
        const username = String(credentials?.username ?? "").trim().slice(0, 100);
        const password = String(credentials?.password ?? "");
        if (!username || !password) return null;
        const meta = getRequestMeta(request);

        const userKey = `u:${username}`;
        const ipKey = meta.clientIp ? `ip:${meta.clientIp}` : null;
        const failures = countRecentLoginFailures(username, meta.clientIp);
        const pendingUser = inFlight.get(userKey) ?? 0;
        const pendingIp = ipKey ? (inFlight.get(ipKey) ?? 0) : 0;
        // The per-username limit is the authoritative one. The per-IP limit is
        // best-effort: on direct LAN access (not via nginx) the IP header is client-set.
        const userLimited = failures.byUser + pendingUser >= LOGIN_THROTTLE_MAX_PER_USER;
        const ipLimited = failures.byIp + pendingIp >= LOGIN_THROTTLE_MAX_PER_IP;
        if (userLimited || ipLimited) {
          logLogin(meta, username, {
            status: 429,
            level: "error",
            outcome: "login_throttled",
            message: `Admin login throttled for "${username}"`,
            reason: userLimited ? "too many failures for user" : "too many failures from IP",
          });
          throw new LoginThrottled();
        }

        const release = reserve(ipKey ? [userKey, ipKey] : [userKey]);
        let user: ReturnType<typeof findUserByUsername>;
        let valid: boolean;
        try {
          user = findUserByUsername(username);
          valid = await bcrypt.compare(password, user?.password_hash ?? DUMMY_HASH);
          if (!user || !valid) {
            logLogin(meta, username, {
              status: 401,
              level: "error",
              outcome: "login_failed",
              message: `Admin login failed for "${username}"`,
              reason: "invalid credentials",
            });
            return null;
          }
        } finally {
          release();
        }

        // Re-read the account: if the password changed (or the user was removed) while
        // bcrypt ran, the session would be refused, so don't record a success.
        const current = findUserByUsername(username);
        if (!current || current.password_hash !== user.password_hash) {
          logLogin(meta, username, {
            status: 401,
            level: "error",
            outcome: "login_rejected",
            message: `Admin login rejected for "${username}": account changed during sign-in`,
            reason: "account changed during sign-in",
          });
          return null;
        }

        logLogin(meta, username, {
          status: 200,
          level: "success",
          outcome: "login",
          message: `Admin login: ${username}`,
        });
        // Fingerprint the hash that was actually verified, so a password reset racing
        // this sign-in can't produce a session stamped with the new password.
        return { id: user.id, name: user.username, pwf: passwordFingerprint(user.password_hash) };
      },
    }),
  ],
  callbacks: {
    ...authConfig.callbacks,
    // Node-only (the edge proxy uses authConfig without this). Ends the session when
    // the account is removed or its password changes: returning null clears it.
    async jwt({ token, user }) {
      const username = (user?.name ?? token.name) as string | undefined;
      const current = username ? findUserByUsername(username) : null;
      if (!current) return null;
      const fingerprint = passwordFingerprint(current.password_hash);
      if (user) {
        const verified = (user as { pwf?: string }).pwf;
        if (!verified || verified !== fingerprint) return null;
        token.pwf = fingerprint;
        return token;
      }
      if (token.pwf !== fingerprint) return null;
      return token;
    },
  },
});
