import Link from "next/link";
import { logoutAction } from "../actions";

const NAV_LINKS = [
  { href: "/admin", label: "Dashboard" },
  { href: "/admin/products", label: "Products" },
  { href: "/admin/upload", label: "CSV import" },
  { href: "/admin/activity", label: "Activity log" },
  { href: "/admin/sync-errors", label: "Sync errors" },
  { href: "/admin/settings", label: "Settings" },
  { href: "/", label: "Price checker" },
];

const linkClass =
  "rounded-lg border border-slate-300 px-3 py-1.5 font-semibold text-slate-700 hover:bg-slate-50";

/** Shared header nav for server-rendered admin pages. */
export function AdminNav({ current }: { current?: string }) {
  return (
    <nav className="flex flex-wrap gap-2 text-sm">
      {NAV_LINKS.filter((l) => l.href !== current).map((link) => (
        <Link key={link.href} href={link.href} className={linkClass}>
          {link.label}
        </Link>
      ))}
      <form action={logoutAction}>
        <button type="submit" className={linkClass}>
          Sign out
        </button>
      </form>
    </nav>
  );
}

export function formatUtc(iso: string | null | undefined): string {
  if (!iso) return "—";
  return iso.replace("T", " ").replace(/\.\d{3}Z$/, "Z");
}

export function formatAgo(iso: string | null | undefined, now = Date.now()): string {
  if (!iso) return "never";
  const diff = Math.max(0, now - Date.parse(iso));
  const min = Math.floor(diff / 60_000);
  if (min < 1) return "just now";
  if (min < 60) return `${min} min ago`;
  const h = Math.floor(min / 60);
  if (h < 48) return `${h} h ago`;
  return `${Math.floor(h / 24)} days ago`;
}

export function levelStyles(level: string) {
  switch (level) {
    case "success":
      return "bg-emerald-100 text-emerald-800";
    case "error":
      return "bg-rose-100 text-rose-800";
    default:
      return "bg-slate-100 text-slate-700";
  }
}

export function statusStyles(status: number) {
  if (status >= 500) return "text-rose-700 font-semibold";
  if (status >= 400) return "text-amber-700 font-semibold";
  return "text-slate-700";
}

/**
 * Deep link to an item in NetSuite, built from NETSUITE_ACCOUNT_ID
 * (e.g. "1234567" or "1234567-sb1"). Returns undefined when unset, so the
 * item id renders as plain text instead of a link.
 */
export function netsuiteItemUrl(itemId: string): string | undefined {
  const account = process.env.NETSUITE_ACCOUNT_ID?.trim().toLowerCase().replace(/_/g, "-");
  if (!account || !/^[a-z0-9-]+$/.test(account)) return undefined;
  return `https://${account}.app.netsuite.com/app/common/item/item.nl?id=${encodeURIComponent(itemId)}`;
}
