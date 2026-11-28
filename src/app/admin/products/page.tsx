import { AdminProductsClient } from "./admin-products-client";

import { requireAdminSession } from "@/lib/admin-audit";

export const dynamic = "force-dynamic";

export default async function AdminProductsPage() {
  await requireAdminSession();
  return <AdminProductsClient />;
}
