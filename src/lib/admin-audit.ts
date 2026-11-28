import { headers } from "next/headers";
import { redirect } from "next/navigation";
import { auth } from "@/auth";
import {
  appendApiActivity,
  type AppendApiActivityInput,
} from "@/lib/api-activity-repository";
import { elapsedMs, getRequestMeta, type RequestMeta } from "@/lib/request-meta";

export type AdminContext = {
  meta: RequestMeta;
  actor: string | null;
};

/** Request metadata + signed-in admin username (null when not signed in). */
export async function getAdminContext(request?: Request): Promise<AdminContext> {
  const source = request ? request.headers : await headers();
  const meta = getRequestMeta({ headers: source });
  const session = await auth();
  return { meta, actor: session?.user?.name ?? null };
}

type AdminLogEntry = Omit<
  AppendApiActivityInput,
  "requestId" | "clientIp" | "durationMs" | "actor"
>;

function defaultOutcome(status: number): string {
  if (status >= 500) return "error";
  if (status >= 400) return "rejected";
  return "ok";
}

/** Best-effort audit row for an admin action; never throws. */
export function logAdminAction(ctx: AdminContext, entry: AdminLogEntry): void {
  try {
    appendApiActivity({
      ...entry,
      outcome: entry.outcome ?? defaultOutcome(entry.status),
      requestId: ctx.meta.requestId,
      clientIp: ctx.meta.clientIp,
      durationMs: elapsedMs(ctx.meta),
      actor: ctx.actor,
    });
  } catch {
    // best-effort
  }
}

/**
 * Defense in depth for admin server components / server actions: proxy.ts already
 * gates /admin/*, but pages that read the DB re-check the session themselves.
 */
export async function requireAdminSession(): Promise<{ username: string }> {
  const session = await auth();
  if (!session?.user) redirect("/admin/login");
  return { username: session.user.name ?? "admin" };
}

/** For route handlers: returns a 401 response when not signed in, else null. */
export async function adminApiGuard(): Promise<Response | null> {
  const session = await auth();
  if (!session?.user) {
    return Response.json({ error: "Unauthorized" }, { status: 401 });
  }
  return null;
}
