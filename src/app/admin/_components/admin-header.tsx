"use client";

import Link from "next/link";
import { usePathname } from "next/navigation";
import { useState } from "react";
import { logoutAction } from "../actions";

/** Customer-facing scan pages, opened in a new tab so the admin session stays put. */
const SCAN_LINKS = [
  { href: "/", label: "Kiosk", title: "Kiosk price checker (/)" },
  { href: "/lookup", label: "Lookup", title: "Employee manual lookup (/lookup)" },
];

const NAV_LINKS = [
  { href: "/admin", label: "Dashboard" },
  { href: "/admin/products", label: "Products" },
  { href: "/admin/activity", label: "Activity log" },
  { href: "/admin/sync-errors", label: "Sync errors" },
  { href: "/admin/data-quality", label: "Data quality" },
  { href: "/admin/upload", label: "CSV import" },
  { href: "/admin/users", label: "Users" },
  { href: "/admin/settings", label: "Settings" },
];

function isActive(pathname: string, href: string) {
  if (href === "/admin") return pathname === "/admin";
  return pathname === href || pathname.startsWith(`${href}/`);
}

/** Top navigation bar shared by all signed-in admin pages. */
export function AdminHeader() {
  const pathname = usePathname() ?? "";
  // The mobile menu is open only for the path it was opened on, so it closes on navigation.
  const [openOn, setOpenOn] = useState<string | null>(null);
  const open = openOn === pathname;

  if (pathname.startsWith("/admin/login")) return null;

  return (
    <header className="sticky top-0 z-40 border-b border-slate-800 bg-slate-900 text-white shadow">
      <div className="mx-auto flex h-14 max-w-7xl items-center gap-4 px-4 sm:px-6">
        <Link href="/admin" className="flex shrink-0 items-center gap-2 font-bold tracking-tight">
          <span
            aria-hidden
            className="grid h-7 w-7 place-items-center rounded-md bg-sky-500 text-sm font-black text-white"
          >
            $
          </span>
          <span>
            Price Checker <span className="font-medium text-slate-400">Admin</span>
          </span>
        </Link>

        <nav aria-label="Admin" className="hidden flex-1 items-center gap-1 xl:flex">
          {NAV_LINKS.map((link) => {
            const active = isActive(pathname, link.href);
            return (
              <Link
                key={link.href}
                href={link.href}
                aria-current={active ? "page" : undefined}
                className={`whitespace-nowrap rounded-md px-2.5 py-1.5 text-sm font-medium transition-colors ${
                  active
                    ? "bg-slate-700 text-white"
                    : "text-slate-300 hover:bg-slate-800 hover:text-white"
                }`}
              >
                {link.label}
              </Link>
            );
          })}
        </nav>

        <div className="ml-auto hidden items-center gap-2 xl:flex">
          <span className="hidden text-xs font-semibold uppercase tracking-wide text-slate-500 2xl:inline">Scan</span>
          {SCAN_LINKS.map((link) => (
            <a
              key={link.href}
              href={link.href}
              target="_blank"
              rel="noreferrer"
              title={link.title}
              className="whitespace-nowrap rounded-md px-2.5 py-1.5 text-sm font-medium text-slate-300 hover:bg-slate-800 hover:text-white"
            >
              {link.label} ↗
            </a>
          ))}
          <form action={logoutAction}>
            <button
              type="submit"
              className="whitespace-nowrap rounded-md border border-slate-600 px-3 py-1.5 text-sm font-medium text-slate-200 hover:bg-slate-800 hover:text-white"
            >
              Sign out
            </button>
          </form>
        </div>

        <button
          type="button"
          className="ml-auto rounded-md p-2 text-slate-300 hover:bg-slate-800 hover:text-white xl:hidden"
          aria-expanded={open}
          aria-controls="admin-mobile-nav"
          aria-label={open ? "Close menu" : "Open menu"}
          onClick={() => setOpenOn(open ? null : pathname)}
        >
          <svg viewBox="0 0 24 24" className="h-6 w-6" fill="none" stroke="currentColor" strokeWidth="2">
            {open ? (
              <path strokeLinecap="round" d="M6 6l12 12M18 6L6 18" />
            ) : (
              <path strokeLinecap="round" d="M4 7h16M4 12h16M4 17h16" />
            )}
          </svg>
        </button>
      </div>

      {open ? (
        <nav id="admin-mobile-nav" aria-label="Admin" className="border-t border-slate-800 px-4 pb-3 xl:hidden">
          <ul className="space-y-1 pt-2">
            {NAV_LINKS.map((link) => {
              const active = isActive(pathname, link.href);
              return (
                <li key={link.href}>
                  <Link
                    href={link.href}
                    aria-current={active ? "page" : undefined}
                    className={`block rounded-md px-3 py-2 text-sm font-medium ${
                      active ? "bg-slate-700 text-white" : "text-slate-300 hover:bg-slate-800 hover:text-white"
                    }`}
                  >
                    {link.label}
                  </Link>
                </li>
              );
            })}
            {SCAN_LINKS.map((link) => (
              <li key={link.href}>
                <a
                  href={link.href}
                  target="_blank"
                  rel="noreferrer"
                  className="block rounded-md px-3 py-2 text-sm font-medium text-slate-300 hover:bg-slate-800 hover:text-white"
                >
                  {link.title} ↗
                </a>
              </li>
            ))}
            <li>
              <form action={logoutAction}>
                <button
                  type="submit"
                  className="block w-full rounded-md px-3 py-2 text-left text-sm font-medium text-slate-300 hover:bg-slate-800 hover:text-white"
                >
                  Sign out
                </button>
              </form>
            </li>
          </ul>
        </nav>
      ) : null}
    </header>
  );
}
