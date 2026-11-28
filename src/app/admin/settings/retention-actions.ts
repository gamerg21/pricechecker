"use server";

import { redirect } from "next/navigation";
import { getAdminContext, logAdminAction, requireAdminSession } from "@/lib/admin-audit";
import { pruneApiActivityNow } from "@/lib/api-activity-repository";
import {
  getActivityRetention,
  MAX_ACTIVITY_RETENTION_DAYS,
  MIN_ACTIVITY_RETENTION_DAYS,
  setActivityRetention,
} from "@/lib/app-settings-repository";

const ROUTE = "/admin/settings/retention";

function parseDays(v: FormDataEntryValue | null): number | null {
  const n = Number.parseInt(String(v ?? ""), 10);
  if (!Number.isFinite(n)) return null;
  if (n < MIN_ACTIVITY_RETENTION_DAYS || n > MAX_ACTIVITY_RETENTION_DAYS) return null;
  return n;
}

export async function saveRetentionAction(formData: FormData) {
  await requireAdminSession();
  const ctx = await getAdminContext();
  const successDays = parseDays(formData.get("successDays"));
  const errorDays = parseDays(formData.get("errorDays"));
  if (successDays == null || errorDays == null) {
    logAdminAction(ctx, {
      route: ROUTE,
      method: "POST",
      status: 400,
      level: "error",
      message: "Retention update rejected: invalid value",
      detail: {
        successDays: String(formData.get("successDays") ?? ""),
        errorDays: String(formData.get("errorDays") ?? ""),
      },
    });
    redirect("/admin/settings?retention=invalid#retention");
  }
  const previous = getActivityRetention();
  setActivityRetention(successDays, errorDays);
  logAdminAction(ctx, {
    route: ROUTE,
    method: "POST",
    status: 200,
    level: "success",
    outcome: "updated",
    message: `Activity retention set: ${successDays}d success/info, ${errorDays}d errors`,
    detail: {
      successDays,
      errorDays,
      previous: { successDays: previous.successDays, errorDays: previous.errorDays },
    },
  });
  redirect("/admin/settings?retention=saved#retention");
}

export async function pruneNowAction() {
  await requireAdminSession();
  const ctx = await getAdminContext();
  const result = pruneApiActivityNow();
  logAdminAction(ctx, {
    route: ROUTE,
    method: "POST",
    status: 200,
    level: "info",
    outcome: "pruned",
    message: `Manual prune deleted ${result.deletedNonError + result.deletedError} row(s)`,
    detail: { ...result },
  });
  redirect("/admin/settings?retention=pruned#retention");
}
