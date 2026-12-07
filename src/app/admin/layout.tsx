import { APP_VERSION } from "@/lib/version";
import { AdminFooter } from "./_components/admin-footer";
import { AdminHeader } from "./_components/admin-header";

export default function AdminLayout({ children }: { children: React.ReactNode }) {
  return (
    <div className="flex min-h-screen flex-col bg-slate-100">
      <AdminHeader />
      <div className="flex flex-1 flex-col">{children}</div>
      <AdminFooter version={APP_VERSION} />
    </div>
  );
}
