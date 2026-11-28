"use server";

import { signOut } from "@/auth";
import { getAdminContext, logAdminAction } from "@/lib/admin-audit";

export async function logoutAction() {
  const ctx = await getAdminContext();
  logAdminAction(ctx, {
    route: "/admin/logout",
    method: "POST",
    status: 200,
    level: "info",
    outcome: "logout",
    message: `Admin logout: ${ctx.actor ?? "unknown"}`,
  });
  await signOut({ redirectTo: "/admin/login" });
}
