import NextAuth, { CredentialsSignin } from "next-auth";
import Credentials from "next-auth/providers/credentials";
import bcrypt from "bcryptjs";
import { appendApiActivity } from "@/lib/api-activity-repository";
import { getRequestMeta } from "@/lib/request-meta";
import {
  countRecentLoginFailures,
  findUserByUsername,
  LOGIN_THROTTLE_MAX_PER_IP,
  LOGIN_THROTTLE_MAX_PER_USER,
  passwordFingerprint,
} from "@/lib/users-repository";
import { authConfig } from "./auth.config";

const LOGIN_ROUTE = "/admin/login";
/** Admin sessions expire after this long without activity. */
const SESSION_MAX_AGE_SECONDS = 12 * 60 * 60;
/** Compared against when the username is unknown, so response time doesn't reveal valid usernames. */
const DUMMY_HASH = bcrypt.hashSync("dummy-password-for-timing", 12);

class LoginThrottled extends CredentialsSignin {
  code = "throttled";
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
      durationMs: Date.now() - meta.startedAt,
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

        const failures = countRecentLoginFailures(username, meta.clientIp);
        if (failures.byUser >= LOGIN_THROTTLE_MAX_PER_USER || failures.byIp >= LOGIN_THROTTLE_MAX_PER_IP) {
          logLogin(meta, username, {
            status: 429,
            level: "error",
            outcome: "login_throttled",
            message: `Admin login throttled for "${username}"`,
            reason: failures.byUser >= LOGIN_THROTTLE_MAX_PER_USER ? "too many failures for user" : "too many failures from IP",
          });
          throw new LoginThrottled();
        }

        const user = findUserByUsername(username);
        const valid = await bcrypt.compare(password, user?.password_hash ?? DUMMY_HASH);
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

        logLogin(meta, username, {
          status: 200,
          level: "success",
          outcome: "login",
          message: `Admin login: ${username}`,
        });
        return { id: user.id, name: user.username };
      },
    }),
  ],
  session: {
    strategy: "jwt",
    maxAge: SESSION_MAX_AGE_SECONDS,
  },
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
        token.pwf = fingerprint;
        return token;
      }
      if (token.pwf !== fingerprint) return null;
      return token;
    },
  },
});
