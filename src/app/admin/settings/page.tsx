import { requireAdminSession } from "@/lib/admin-audit";
import { firstParam, type SearchParamsRecord } from "@/lib/activity-filters";
import { RetentionSection } from "./retention-section";
import { SettingsClient } from "./settings-client";

export const dynamic = "force-dynamic";

export default async function AdminSettingsPage({
  searchParams,
}: {
  searchParams: Promise<SearchParamsRecord>;
}) {
  await requireAdminSession();
  const sp = await searchParams;
  return (
    <SettingsClient>
      <RetentionSection status={firstParam(sp.retention) || undefined} />
    </SettingsClient>
  );
}
