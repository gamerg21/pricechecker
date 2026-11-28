import { requireAdminSession } from "@/lib/admin-audit";
import { getLastCompareSummary } from "@/lib/app-settings-repository";
import { MAX_CSV_UPLOAD_BYTES } from "@/lib/csv-parser";
import { netsuiteItemUrl } from "../../_components/admin-nav";
import { CompareClient } from "./compare-client";

export const dynamic = "force-dynamic";

const ID_PLACEHOLDER = "__NETSUITE_ID__";

export default async function NetSuiteComparePage() {
  await requireAdminSession();
  return (
    <CompareClient
      lastSummary={getLastCompareSummary()}
      maxBytes={MAX_CSV_UPLOAD_BYTES}
      // The client can't read NETSUITE_ACCOUNT_ID, so pass a link template instead.
      netsuiteUrlTemplate={netsuiteItemUrl(ID_PLACEHOLDER) ?? null}
      idPlaceholder={ID_PLACEHOLDER}
    />
  );
}
