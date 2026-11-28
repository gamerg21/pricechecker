import { UploadClient } from "./upload-client";

import { requireAdminSession } from "@/lib/admin-audit";

export const dynamic = "force-dynamic";

export default async function AdminUploadPage() {
  await requireAdminSession();
  return <UploadClient />;
}
