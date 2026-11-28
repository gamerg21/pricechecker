"use server";

import { headers } from "next/headers";
import { signIn } from "@/auth";
import { AuthError } from "next-auth";
import { logAdminAction } from "@/lib/admin-audit";
import { getRequestMeta } from "@/lib/request-meta";

const ROUTE = "/admin/login";

function isRedirect(error: unknown): boolean {
  const digest = (error as { digest?: unknown } | null)?.digest;
  return typeof digest === "string" && digest.startsWith("NEXT_REDIRECT");
}

export async function loginAction(
  _prev: { error: string } | null,
  formData: FormData,
): Promise<{ error: string } | null> {
  const meta = getRequestMeta({ headers: await headers() });
  // The attempted username is recorded (never the password) so failed logins are traceable.
  const username = String(formData.get("username") ?? "").trim().slice(0, 100) || null;
  const ctx = { meta, actor: username };

  try {
    await signIn("credentials", {
      username: formData.get("username"),
      password: formData.get("password"),
      redirectTo: "/admin",
    });
  } catch (error) {
    if (error instanceof AuthError) {
      logAdminAction(ctx, {
        route: ROUTE,
        method: "POST",
        status: 401,
        level: "error",
        outcome: "login_failed",
        message: `Admin login failed for "${username ?? ""}"`,
        reason: error.type,
      });
      return { error: "Invalid username or password." };
    }
    if (isRedirect(error)) {
      logAdminAction(ctx, {
        route: ROUTE,
        method: "POST",
        status: 200,
        level: "success",
        outcome: "login",
        message: `Admin login: ${username ?? ""}`,
      });
    }
    // Re-throw redirect errors so Next.js can handle the navigation
    throw error;
  }
  return null;
}
