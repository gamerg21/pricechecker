import Link from "next/link";
import { requireAdminSession } from "@/lib/admin-audit";
import { firstParam, isoDaysAgo, type SearchParamsRecord } from "@/lib/activity-filters";
import {
  countUnattributedSyncErrors,
  listSyncErrorGroups,
} from "@/lib/api-activity-repository";
import { getActivityRetention } from "@/lib/app-settings-repository";
import { AdminNav, formatAgo, formatUtc, netsuiteItemUrl } from "../_components/admin-nav";

export const dynamic = "force-dynamic";

const SYNC_ROUTE = "/api/sync/products";
const PAGE_SIZE = 50;
const WINDOWS = [1, 7, 30, 90, 180];

const inputClass =
  "w-full rounded-lg border border-slate-300 bg-white px-2 py-1.5 text-sm shadow-sm focus:border-slate-500 focus:outline-none focus:ring-2 focus:ring-slate-200";
const labelClass = "mb-1 block text-xs font-semibold uppercase tracking-wide text-slate-500";

function buildQuery(params: Record<string, string | number | boolean | null>): string {
  const sp = new URLSearchParams();
  for (const [k, v] of Object.entries(params)) {
    if (v === null || v === false || v === "") continue;
    sp.set(k, String(v === true ? "1" : v));
  }
  const s = sp.toString();
  return s ? `?${s}` : "";
}

export default async function SyncErrorsPage({
  searchParams,
}: {
  searchParams: Promise<SearchParamsRecord>;
}) {
  await requireAdminSession();
  const sp = await searchParams;
  const daysParam = Number.parseInt(firstParam(sp.days) || "30", 10);
  const days = WINDOWS.includes(daysParam) ? daysParam : 30;
  const q = firstParam(sp.q) || null;
  const unresolvedOnly = firstParam(sp.unresolved) === "1";
  const pageParam = Number.parseInt(firstParam(sp.page) || "1", 10);
  const page = Number.isFinite(pageParam) && pageParam > 0 ? pageParam : 1;

  const sinceIso = isoDaysAgo(days);
  const { groups, total } = listSyncErrorGroups({
    route: SYNC_ROUTE,
    sinceIso,
    q,
    unresolvedOnly,
    limit: PAGE_SIZE,
    offset: (page - 1) * PAGE_SIZE,
  });
  const unattributed = countUnattributedSyncErrors(SYNC_ROUTE, sinceIso);
  const retention = getActivityRetention();
  const pageCount = Math.max(1, Math.ceil(total / PAGE_SIZE));
  const base = { days, q, unresolved: unresolvedOnly };

  return (
    <main className="min-h-screen bg-slate-100 p-6 text-slate-900">
      <div className="mx-auto max-w-7xl space-y-4 rounded-xl bg-white p-6 shadow">
        <header className="flex flex-col gap-3 border-b border-slate-200 pb-4 sm:flex-row sm:items-start sm:justify-between">
          <div>
            <h1 className="text-2xl font-bold">Sync errors</h1>
            <p className="text-sm text-slate-600">
              Rejected <code className="rounded bg-slate-100 px-1 py-0.5 font-mono text-xs">{SYNC_ROUTE}</code>{" "}
              calls grouped by NetSuite internal id (Celigo&apos;s <em>traceKey</em>). An item is
              marked <strong>in catalog</strong> once a product with that id exists locally.
              Error rows are kept {retention.errorDays} days.
            </p>
          </div>
          <AdminNav current="/admin/sync-errors" />
        </header>

        <form method="get" className="grid gap-3 rounded-xl border border-slate-200 bg-slate-50 p-4 sm:grid-cols-4">
          <label className="block">
            <span className={labelClass}>Item id / SKU / barcode</span>
            <input name="q" defaultValue={q ?? ""} className={inputClass} placeholder="Exact match" />
          </label>
          <label className="block">
            <span className={labelClass}>Window</span>
            <select name="days" defaultValue={String(days)} className={inputClass}>
              {WINDOWS.map((d) => (
                <option key={d} value={d}>
                  Last {d} day{d === 1 ? "" : "s"}
                </option>
              ))}
            </select>
          </label>
          <label className="flex items-end gap-2 pb-2 text-sm">
            <input
              type="checkbox"
              name="unresolved"
              value="1"
              defaultChecked={unresolvedOnly}
              className="h-4 w-4 accent-slate-900"
            />
            Not yet in catalog only
          </label>
          <div className="flex items-end gap-2">
            <button
              type="submit"
              className="rounded-lg bg-slate-900 px-4 py-2 text-sm font-semibold text-white hover:bg-slate-800"
            >
              Apply
            </button>
            <a
              href={`/api/admin/activity/export${buildQuery({
                route: SYNC_ROUTE,
                level: "error",
                from: sinceIso.slice(0, 10),
              })}`}
              className="rounded-lg border border-slate-300 px-4 py-2 text-sm font-semibold text-slate-700 hover:bg-slate-100"
            >
              Export raw rows
            </a>
          </div>
        </form>

        <p className="text-sm text-slate-600">
          {total.toLocaleString()} item(s) with rejections in the last {days} day(s).
          {unattributed > 0 ? (
            <>
              {" "}
              <Link
                href={`/admin/activity${buildQuery({ route: SYNC_ROUTE, level: "error", from: sinceIso.slice(0, 10) })}`}
                className="text-sky-700 underline-offset-2 hover:underline"
              >
                {unattributed.toLocaleString()} more rejection(s)
              </Link>{" "}
              had no item id (bad key, invalid JSON, empty body, or logged before item ids were
              recorded).
            </>
          ) : null}
        </p>

        {groups.length === 0 ? (
          <p className="rounded-lg bg-emerald-50 px-3 py-2 text-sm text-emerald-700">
            No rejected items in this window.
          </p>
        ) : (
          <div className="overflow-x-auto">
            <table className="w-full min-w-[1000px] border-collapse text-left text-sm">
              <thead>
                <tr className="border-b border-slate-200 bg-slate-50">
                  <th className="p-2 font-semibold">NetSuite item</th>
                  <th className="p-2 font-semibold">SKU / barcode</th>
                  <th className="p-2 font-semibold">Count</th>
                  <th className="p-2 font-semibold">First seen</th>
                  <th className="p-2 font-semibold">Last seen</th>
                  <th className="p-2 font-semibold">Latest reason</th>
                  <th className="p-2 font-semibold">Status</th>
                </tr>
              </thead>
              <tbody>
                {groups.map((g) => (
                  <tr key={g.itemId} className="border-b border-slate-100 align-top">
                    <td className="p-2 font-mono text-xs">
                      <a
                        href={netsuiteItemUrl(g.itemId)}
                        target="_blank"
                        rel="noreferrer"
                        className="font-semibold text-sky-700 underline-offset-2 hover:underline"
                      >
                        {g.itemId}
                      </a>
                      <Link
                        href={`/admin/activity${buildQuery({ route: SYNC_ROUTE, q: g.itemId })}`}
                        className="block text-slate-500 hover:text-slate-800"
                      >
                        history
                      </Link>
                    </td>
                    <td className="p-2 font-mono text-xs text-slate-700">
                      {g.sku ?? <span className="text-slate-400">—</span>}
                      <span className="block text-slate-500">{g.barcode ?? "no UPC"}</span>
                    </td>
                    <td className="p-2 font-mono text-xs">{g.count.toLocaleString()}</td>
                    <td className="whitespace-nowrap p-2 font-mono text-xs text-slate-600">
                      {formatUtc(g.firstSeen)}
                    </td>
                    <td className="whitespace-nowrap p-2 font-mono text-xs text-slate-600">
                      {formatUtc(g.lastSeen)}
                      <span className="block text-slate-400">{formatAgo(g.lastSeen)}</span>
                    </td>
                    <td className="max-w-sm p-2 text-rose-700">
                      {g.latestReason ?? g.latestMessage ?? "—"}
                      {g.latestStatus ? (
                        <span className="ml-1 font-mono text-xs text-slate-500">({g.latestStatus})</span>
                      ) : null}
                    </td>
                    <td className="p-2 text-xs">
                      {g.inCatalog ? (
                        <span className="inline-block rounded-full bg-emerald-100 px-2 py-0.5 font-semibold text-emerald-800">
                          in catalog
                        </span>
                      ) : (
                        <span className="inline-block rounded-full bg-rose-100 px-2 py-0.5 font-semibold text-rose-800">
                          missing
                        </span>
                      )}
                      {g.catalogName ? (
                        <span className="mt-1 block text-slate-600">{g.catalogName}</span>
                      ) : null}
                      {g.lastSuccessAt ? (
                        <span className="mt-1 block text-slate-500">
                          last OK sync {formatAgo(g.lastSuccessAt)}
                        </span>
                      ) : null}
                    </td>
                  </tr>
                ))}
              </tbody>
            </table>
          </div>
        )}

        <nav className="flex items-center justify-between text-sm" aria-label="Pagination">
          <span className="text-slate-600">
            Page {page} of {pageCount}
          </span>
          <div className="flex gap-2">
            {page > 1 ? (
              <Link
                href={`/admin/sync-errors${buildQuery({ ...base, page: page - 1 })}`}
                className="rounded-lg border border-slate-300 px-3 py-1.5 font-semibold text-slate-700 hover:bg-slate-50"
              >
                Previous
              </Link>
            ) : null}
            {page < pageCount ? (
              <Link
                href={`/admin/sync-errors${buildQuery({ ...base, page: page + 1 })}`}
                className="rounded-lg border border-slate-300 px-3 py-1.5 font-semibold text-slate-700 hover:bg-slate-50"
              >
                Next
              </Link>
            ) : null}
          </div>
        </nav>
      </div>
    </main>
  );
}
