import Link from "next/link";
import { requireAdminSession } from "@/lib/admin-audit";
import {
  listActivityRoutes,
  listApiActivityPage,
  type ApiActivityRecord,
} from "@/lib/api-activity-repository";
import {
  filtersToQuery,
  firstParam as one,
  parseActivityFilters,
  type SearchParamsRecord as SearchParams,
} from "@/lib/activity-filters";
import {
  AdminNav,
  formatUtc,
  levelStyles,
  netsuiteItemUrl,
  statusStyles,
} from "../_components/admin-nav";

export const dynamic = "force-dynamic";

const PAGE_SIZE = 50;

const inputClass =
  "w-full rounded-lg border border-slate-300 bg-white px-2 py-1.5 text-sm shadow-sm focus:border-slate-500 focus:outline-none focus:ring-2 focus:ring-slate-200";
const labelClass = "mb-1 block text-xs font-semibold uppercase tracking-wide text-slate-500";

function MetaRow({ label, value }: { label: string; value: React.ReactNode }) {
  if (value == null || value === "") return null;
  return (
    <div className="flex gap-2">
      <dt className="w-24 shrink-0 text-slate-500">{label}</dt>
      <dd className="break-all font-mono text-slate-800">{value}</dd>
    </div>
  );
}

function RowDetails({ row }: { row: ApiActivityRecord }) {
  const hasExtra = row.detail || row.payload || row.requestId || row.clientIp;
  if (!hasExtra) return <span className="text-slate-400">—</span>;
  return (
    <details className="group">
      <summary className="cursor-pointer select-none text-xs font-semibold text-slate-600 hover:text-slate-900">
        Show
      </summary>
      <div className="mt-2 w-[min(42rem,80vw)] space-y-3 rounded-lg border border-slate-200 bg-slate-50 p-3 text-xs">
        <dl className="space-y-1">
          <MetaRow label="Activity id" value={row.id} />
          <MetaRow label="Request id" value={row.requestId} />
          <MetaRow label="Client IP" value={row.clientIp} />
          <MetaRow label="Actor" value={row.actor} />
          <MetaRow label="Outcome" value={row.outcome} />
          <MetaRow label="Duration" value={row.durationMs != null ? `${row.durationMs} ms` : null} />
          <MetaRow label="Reason" value={row.reason} />
          <MetaRow label="Barcode" value={row.barcode} />
          <MetaRow label="SKU" value={row.sku} />
        </dl>
        {row.detail ? (
          <div>
            <p className="mb-1 font-semibold text-slate-700">Detail</p>
            <pre className="max-h-64 overflow-auto rounded-md bg-white p-2 font-mono text-slate-700">
              {JSON.stringify(row.detail, null, 2)}
            </pre>
          </div>
        ) : null}
        {row.payload ? (
          <div>
            <p className="mb-1 font-semibold text-slate-700">Request payload (redacted)</p>
            <pre className="max-h-80 overflow-auto rounded-md bg-white p-2 font-mono text-slate-700">
              {row.payload}
            </pre>
          </div>
        ) : null}
      </div>
    </details>
  );
}

export default async function AdminActivityPage({
  searchParams,
}: {
  searchParams: Promise<SearchParams>;
}) {
  await requireAdminSession();
  const sp = await searchParams;
  const filters = parseActivityFilters(sp);
  const pageParam = Number.parseInt(one(sp.page) || "1", 10);
  const { rows, total, page, pageSize } = listApiActivityPage(filters, {
    page: Number.isFinite(pageParam) ? pageParam : 1,
    pageSize: PAGE_SIZE,
  });
  const routes = listActivityRoutes();
  const pageCount = Math.max(1, Math.ceil(total / pageSize));
  const hasFilters = Object.values(filters).some(Boolean);

  return (
    <main className="min-h-screen bg-slate-100 p-6 text-slate-900">
      <div className="mx-auto max-w-7xl space-y-4 rounded-xl bg-white p-6 shadow">
        <header className="flex flex-col gap-3 border-b border-slate-200 pb-4 sm:flex-row sm:items-start sm:justify-between">
          <div>
            <h1 className="text-2xl font-bold">Activity log</h1>
            <p className="text-sm text-slate-600">
              Sync calls, CSV imports, and admin actions. Successful barcode lookups are not
              logged. Times are UTC. Older rows are pruned per the retention setting.
            </p>
          </div>
          <AdminNav current="/admin/activity" />
        </header>

        <form method="get" className="grid gap-3 rounded-xl border border-slate-200 bg-slate-50 p-4 sm:grid-cols-3 lg:grid-cols-7">
          <label className="block lg:col-span-2">
            <span className={labelClass}>Search</span>
            <input
              name="q"
              defaultValue={filters.q ?? ""}
              placeholder="Message, item id, SKU, barcode, request id"
              className={inputClass}
            />
          </label>
          <label className="block">
            <span className={labelClass}>Level</span>
            <select name="level" defaultValue={filters.level ?? ""} className={inputClass}>
              <option value="">Any</option>
              <option value="success">success</option>
              <option value="error">error</option>
              <option value="info">info</option>
            </select>
          </label>
          <label className="block">
            <span className={labelClass}>Route</span>
            <select name="route" defaultValue={filters.route ?? ""} className={inputClass}>
              <option value="">Any</option>
              {routes.map((r) => (
                <option key={r} value={r}>
                  {r}
                </option>
              ))}
            </select>
          </label>
          <label className="block">
            <span className={labelClass}>Status</span>
            <input
              name="status"
              defaultValue={filters.status ?? ""}
              placeholder="400 or 4xx"
              className={inputClass}
            />
          </label>
          <label className="block">
            <span className={labelClass}>From</span>
            <input type="date" name="from" defaultValue={filters.from ?? ""} className={inputClass} />
          </label>
          <label className="block">
            <span className={labelClass}>To</span>
            <input type="date" name="to" defaultValue={filters.to ?? ""} className={inputClass} />
          </label>
          <div className="flex flex-wrap items-end gap-2 sm:col-span-3 lg:col-span-7">
            <button
              type="submit"
              className="rounded-lg bg-slate-900 px-4 py-2 text-sm font-semibold text-white hover:bg-slate-800"
            >
              Apply filters
            </button>
            {hasFilters ? (
              <Link
                href="/admin/activity"
                className="rounded-lg border border-slate-300 px-4 py-2 text-sm font-semibold text-slate-700 hover:bg-slate-100"
              >
                Clear
              </Link>
            ) : null}
            <a
              href={`/api/admin/activity/export${filtersToQuery(filters)}`}
              className="rounded-lg border border-slate-300 px-4 py-2 text-sm font-semibold text-slate-700 hover:bg-slate-100"
            >
              Export CSV
            </a>
            <span className="ml-auto text-sm text-slate-600">
              {total.toLocaleString()} matching row(s)
            </span>
          </div>
        </form>

        {rows.length === 0 ? (
          <p className="text-sm text-slate-600">
            No activity matches these filters.
          </p>
        ) : (
          <div className="overflow-x-auto">
            <table className="w-full min-w-[1100px] border-collapse text-left text-sm">
              <thead>
                <tr className="border-b border-slate-200 bg-slate-50">
                  <th className="p-2 font-semibold">Time (UTC)</th>
                  <th className="p-2 font-semibold">Route</th>
                  <th className="p-2 font-semibold">Status</th>
                  <th className="p-2 font-semibold">Level</th>
                  <th className="p-2 font-semibold">Item / actor</th>
                  <th className="p-2 font-semibold">Message</th>
                  <th className="p-2 font-semibold">ms</th>
                  <th className="p-2 font-semibold">Details</th>
                </tr>
              </thead>
              <tbody>
                {rows.map((row) => (
                  <tr key={row.id} className="border-b border-slate-100 align-top">
                    <td className="whitespace-nowrap p-2 font-mono text-xs text-slate-600">
                      {formatUtc(row.createdAt)}
                    </td>
                    <td className="p-2 font-mono text-xs">
                      <span className="text-slate-500">{row.method}</span> {row.route}
                    </td>
                    <td className={`p-2 font-mono text-xs ${statusStyles(row.status)}`}>
                      {row.status}
                    </td>
                    <td className="p-2">
                      <span
                        className={`inline-block rounded-full px-2 py-0.5 text-xs font-semibold ${levelStyles(row.level)}`}
                      >
                        {row.level}
                      </span>
                      {row.outcome ? (
                        <span className="mt-1 block text-xs text-slate-500">{row.outcome}</span>
                      ) : null}
                    </td>
                    <td className="p-2 font-mono text-xs">
                      {row.itemId ? (
                        <a
                          href={netsuiteItemUrl(row.itemId)}
                          target="_blank"
                          rel="noreferrer"
                          className="text-sky-700 underline-offset-2 hover:underline"
                          title="Open in NetSuite"
                        >
                          {row.itemId}
                        </a>
                      ) : null}
                      {row.actor ? <span className="block text-slate-600">{row.actor}</span> : null}
                      {row.clientIp ? <span className="block text-slate-400">{row.clientIp}</span> : null}
                    </td>
                    <td className="max-w-md p-2 text-slate-800">
                      {row.message}
                      {row.reason && !row.message.includes(row.reason) ? (
                        <span className="block text-xs text-rose-700">{row.reason}</span>
                      ) : null}
                    </td>
                    <td className="p-2 font-mono text-xs text-slate-600">
                      {row.durationMs ?? "—"}
                    </td>
                    <td className="p-2">
                      <RowDetails row={row} />
                    </td>
                  </tr>
                ))}
              </tbody>
            </table>
          </div>
        )}

        <nav className="flex items-center justify-between text-sm" aria-label="Pagination">
          <span className="text-slate-600">
            Page {page.toLocaleString()} of {pageCount.toLocaleString()}
          </span>
          <div className="flex gap-2">
            {page > 1 ? (
              <Link
                href={`/admin/activity${filtersToQuery(filters, { page: String(page - 1) })}`}
                className="rounded-lg border border-slate-300 px-3 py-1.5 font-semibold text-slate-700 hover:bg-slate-50"
              >
                Previous
              </Link>
            ) : null}
            {page < pageCount ? (
              <Link
                href={`/admin/activity${filtersToQuery(filters, { page: String(page + 1) })}`}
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
