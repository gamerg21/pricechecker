import Link from "next/link";
import { requireAdminSession } from "@/lib/admin-audit";
import { firstParam, isoDaysAgo, type SearchParamsRecord } from "@/lib/activity-filters";
import { getActivityRetention, getLastCompareSummary } from "@/lib/app-settings-repository";
import { adminAuditRetentionDays } from "@/lib/api-activity-repository";
import {
  conflictWindowDays,
  countPriceChangesSince,
  listBarcodeConflicts,
  listNonPositivePriceProducts,
  listPriceHistory,
  listProductsNotSeenSince,
  type QualityProduct,
} from "@/lib/data-quality-repository";
import { formatAgo, formatUtc, netsuiteItemUrl } from "../_components/admin-nav";

export const dynamic = "force-dynamic";

const CONFLICT_PAGE_SIZE = 50;
const HISTORY_PAGE_SIZE = 50;
const PRODUCT_LIST_CAP = 100;
const CONFLICT_WINDOWS = [7, 30, 90, 180];
const DEFAULT_NOT_SEEN_DAYS = 30;

const inputClass =
  "w-full rounded-lg border border-slate-300 bg-white px-2 py-1.5 text-sm shadow-sm focus:border-slate-500 focus:outline-none focus:ring-2 focus:ring-slate-200";
const labelClass = "mb-1 block text-xs font-semibold uppercase tracking-wide text-slate-500";
const buttonClass =
  "rounded-lg bg-slate-900 px-4 py-2 text-sm font-semibold text-white hover:bg-slate-800";
const pagerClass =
  "rounded-lg border border-slate-300 px-3 py-1.5 font-semibold text-slate-700 hover:bg-slate-50";

type Params = { days: number; cdays: number; cq: string | null; cpage: number; history: string | null; hpage: number };

function buildQuery(params: Partial<Params>, hash = ""): string {
  const sp = new URLSearchParams();
  for (const [k, v] of Object.entries(params)) {
    if (v === null || v === undefined || v === "") continue;
    sp.set(k, String(v));
  }
  const s = sp.toString();
  return `/admin/data-quality${s ? `?${s}` : ""}${hash}`;
}

function positiveInt(raw: string, fallback: number, max: number): number {
  const n = Number.parseInt(raw, 10);
  return Number.isFinite(n) && n > 0 ? Math.min(n, max) : fallback;
}

const usd = new Intl.NumberFormat("en-US", { style: "currency", currency: "USD" });
function money(v: number | null): string {
  return v == null ? "—" : usd.format(v);
}

function msToIso(ms: number | null): string | null {
  return ms == null ? null : new Date(ms).toISOString();
}

function ItemLink({ id }: { id: string }) {
  return (
    <a
      href={netsuiteItemUrl(id)}
      target="_blank"
      rel="noreferrer"
      className="font-semibold text-sky-700 underline-offset-2 hover:underline"
    >
      {id}
    </a>
  );
}

function Tile({ label, value, hint, href, warn }: { label: string; value: string; hint?: string; href: string; warn?: boolean }) {
  return (
    <a
      href={href}
      className="block rounded-xl border border-slate-200 bg-slate-50 p-4 transition hover:border-slate-300 hover:bg-white"
    >
      <p className="text-xs font-semibold uppercase tracking-wide text-slate-500">{label}</p>
      <p className={`mt-1 text-2xl font-bold tabular-nums ${warn ? "text-amber-700" : "text-slate-900"}`}>{value}</p>
      {hint ? <p className="mt-1 text-xs text-slate-500">{hint}</p> : null}
    </a>
  );
}

function ProductTable({ rows, showLastSeen }: { rows: QualityProduct[]; showLastSeen?: boolean }) {
  return (
    <div className="overflow-x-auto">
      <table className="w-full min-w-[800px] border-collapse text-left text-sm">
        <thead>
          <tr className="border-b border-slate-200 bg-slate-50">
            <th className="p-2 font-semibold">NetSuite id</th>
            <th className="p-2 font-semibold">Barcode</th>
            <th className="p-2 font-semibold">SKU</th>
            <th className="p-2 font-semibold">Name</th>
            <th className="p-2 font-semibold">Price</th>
            <th className="p-2 font-semibold">Wholesale</th>
            <th className="p-2 font-semibold">{showLastSeen ? "Last seen" : "Source last modified"}</th>
          </tr>
        </thead>
        <tbody>
          {rows.map((p) => (
            <tr key={p.id} className="border-b border-slate-100 align-top">
              <td className="p-2 font-mono text-xs">
                <ItemLink id={p.id} />
              </td>
              <td className="p-2 font-mono text-xs">{p.barcode}</td>
              <td className="p-2 font-mono text-xs text-slate-700">{p.sku}</td>
              <td className="p-2">{p.name}</td>
              <td className="p-2 tabular-nums">{money(p.price)}</td>
              <td className="p-2 tabular-nums text-slate-500">{money(p.wholesalePrice)}</td>
              <td className="whitespace-nowrap p-2 font-mono text-xs text-slate-600">
                {showLastSeen ? (
                  <>
                    {formatUtc(msToIso(p.lastSeenAt))}
                    <span className="block text-slate-400">{formatAgo(msToIso(p.lastSeenAt))}</span>
                  </>
                ) : (
                  p.updatedAt
                )}
              </td>
            </tr>
          ))}
        </tbody>
      </table>
    </div>
  );
}

export default async function DataQualityPage({
  searchParams,
}: {
  searchParams: Promise<SearchParamsRecord>;
}) {
  await requireAdminSession();
  const sp = await searchParams;
  const cdaysParam = positiveInt(firstParam(sp.cdays), 30, 3650);
  const params: Params = {
    days: positiveInt(firstParam(sp.days), DEFAULT_NOT_SEEN_DAYS, 3650),
    cdays: CONFLICT_WINDOWS.includes(cdaysParam) ? cdaysParam : 30,
    cq: firstParam(sp.cq) || null,
    cpage: positiveInt(firstParam(sp.cpage), 1, 100_000),
    history: firstParam(sp.history) || null,
    hpage: positiveInt(firstParam(sp.hpage), 1, 100_000),
  };

  const retention = getActivityRetention();
  const compare = getLastCompareSummary();
  // Sync rows older than the success retention are pruned, so don't scan further back for
  // them; CSV-import rows are audit rows and keep the requested window up to the audit floor.
  const auditDays = adminAuditRetentionDays(retention);
  const windows = conflictWindowDays(params.cdays, retention);
  const conflictWindowLabel =
    windows.syncDays === windows.csvDays ? `${windows.syncDays}d` : `${windows.syncDays}d sync, ${windows.csvDays}d CSV`;
  const conflicts = listBarcodeConflicts({
    syncSinceIso: isoDaysAgo(windows.syncDays),
    csvSinceIso: isoDaysAgo(windows.csvDays),
    q: params.cq,
    limit: CONFLICT_PAGE_SIZE,
    offset: (params.cpage - 1) * CONFLICT_PAGE_SIZE,
  });
  const nonPositive = listNonPositivePriceProducts(PRODUCT_LIST_CAP);
  const notSeen = listProductsNotSeenSince(params.days, PRODUCT_LIST_CAP);
  const history = listPriceHistory({
    q: params.history,
    limit: HISTORY_PAGE_SIZE,
    offset: (params.hpage - 1) * HISTORY_PAGE_SIZE,
  });
  const priceChanges7d = countPriceChangesSince(7);
  const conflictPages = Math.max(1, Math.ceil(conflicts.total / CONFLICT_PAGE_SIZE));
  const historyPages = Math.max(1, Math.ceil(history.total / HISTORY_PAGE_SIZE));

  return (
    <main className="p-4 text-slate-900 sm:p-6">
      <div className="mx-auto max-w-7xl space-y-8 rounded-xl bg-white p-6 shadow">
        <header className="flex flex-col gap-3 border-b border-slate-200 pb-4 sm:flex-row sm:items-start sm:justify-between">
          <div>
            <h1 className="text-2xl font-bold">Data quality</h1>
            <p className="text-sm text-slate-600">
              Problems in the catalog that the sync does not reject on its own: shared UPCs, $0
              prices, items no longer being sent, and price changes. Times are UTC.
            </p>
          </div>
          <Link href="/admin/data-quality/compare" className={`${buttonClass} shrink-0`}>
            Run NetSuite compare
          </Link>
        </header>

        <section className="grid gap-4 sm:grid-cols-2 lg:grid-cols-5">
          <Tile
            label={`Barcode conflicts (${conflictWindowLabel})`}
            value={conflicts.total.toLocaleString()}
            hint="UPCs moved between item ids"
            href="#barcode-conflicts"
            warn={conflicts.total > 0}
          />
          <Tile
            label="Price ≤ $0"
            value={nonPositive.total.toLocaleString()}
            href="#zero-price"
            warn={nonPositive.total > 0}
          />
          <Tile
            label={`Not seen in ${params.days}d`}
            value={notSeen.total.toLocaleString()}
            hint="No sync or CSV write"
            href="#not-seen"
            warn={notSeen.total > 0}
          />
          <Tile label="Price changes (7d)" value={priceChanges7d.toLocaleString()} href="#price-history" />
          <Tile
            label="Last NetSuite compare"
            value={compare ? formatAgo(compare.comparedAt) : "never"}
            hint={compare ? compare.fileName : "Upload a full export"}
            href="#compare"
          />
        </section>

        {/* Compare summary */}
        <section id="compare" className="scroll-mt-20 space-y-3">
          <div className="flex flex-wrap items-end justify-between gap-2">
            <h2 className="text-lg font-bold">Latest NetSuite compare</h2>
            <Link href="/admin/data-quality/compare" className="text-sm font-semibold text-sky-700 hover:underline">
              {compare ? "Re-run with a new export →" : "Run a compare →"}
            </Link>
          </div>
          {compare ? (
            <div className="rounded-xl border border-slate-200 bg-slate-50 p-4 text-sm">
              <p className="text-slate-600">
                <span className="font-semibold text-slate-900">{compare.fileName}</span> · compared{" "}
                {formatUtc(compare.comparedAt)} ({formatAgo(compare.comparedAt)})
                {compare.actor ? ` by ${compare.actor}` : ""} · {compare.exportRows.toLocaleString()} rows,{" "}
                {compare.exportIds.toLocaleString()} ids vs {compare.localProducts.toLocaleString()} local products
              </p>
              <dl className="mt-3 grid gap-3 sm:grid-cols-3 lg:grid-cols-7">
                {(
                  [
                    ["Missing locally", compare.counts.missingLocally],
                    ["Local, not in export", compare.counts.localNotInExport],
                    ["Price differences", compare.counts.priceDiffs],
                    ["UPC mismatches", compare.counts.barcodeMismatches],
                    ["Shared UPCs", compare.counts.sharedUpcs],
                    ["Placeholder UPCs", compare.counts.placeholderUpcs ?? 0],
                    ["Missing data / duplicate ids", compare.counts.missingData],
                  ] as const
                ).map(([label, n]) => (
                  <div key={label}>
                    <dt className="text-xs font-semibold uppercase tracking-wide text-slate-500">{label}</dt>
                    <dd className={`text-xl font-bold tabular-nums ${n > 0 ? "text-amber-700" : "text-emerald-700"}`}>
                      {n.toLocaleString()}
                    </dd>
                  </div>
                ))}
              </dl>
              <p className="mt-3 text-xs text-slate-500">
                Only the counts are stored. Re-run the compare to see and download the lists.
              </p>
            </div>
          ) : (
            <p className="rounded-lg bg-slate-50 px-3 py-2 text-sm text-slate-600">
              No compare has been run yet. It detects items the sync never sent (for example because
              of a saved-search filter) and items that were removed or inactivated in NetSuite.
            </p>
          )}
        </section>

        {/* Barcode conflicts */}
        <section id="barcode-conflicts" className="scroll-mt-20 space-y-3">
          <div>
            <h2 className="text-lg font-bold">
              Barcode conflicts{" "}
              <span className="text-sm font-medium text-slate-500">({conflicts.total.toLocaleString()})</span>
            </h2>
            <p className="text-sm text-slate-600">
              Syncs where a UPC belonged to a different NetSuite item (reassigned, merged, or skipped
              as stale), grouped by UPC. A UPC that keeps flipping between ids is shared in NetSuite
              and needs fixing there. Built from the activity log, which keeps sync rows{" "}
              {retention.successDays} days and CSV-import rows {auditDays} days. Batch syncs and CSV
              imports are included, but each request
              records only its first 25 (sync) or 100 (CSV) conflicts, so a large batch may show only
              some of them.
            </p>
          </div>
          <form method="get" action="/admin/data-quality#barcode-conflicts" className="grid gap-3 rounded-xl border border-slate-200 bg-slate-50 p-4 sm:grid-cols-4">
            <input type="hidden" name="days" value={params.days} />
            {params.history ? <input type="hidden" name="history" value={params.history} /> : null}
            <label className="block">
              <span className={labelClass}>UPC or item id</span>
              <input name="cq" defaultValue={params.cq ?? ""} className={inputClass} placeholder="Exact match" />
            </label>
            <label className="block">
              <span className={labelClass}>Window</span>
              <select name="cdays" defaultValue={String(params.cdays)} className={inputClass}>
                {CONFLICT_WINDOWS.map((d) => (
                  <option key={d} value={d}>
                    Last {d} days
                  </option>
                ))}
              </select>
            </label>
            <div className="flex items-end">
              <button type="submit" className={buttonClass}>
                Apply
              </button>
            </div>
          </form>
          {windows.syncDays !== params.cdays || windows.csvDays !== params.cdays ? (
            <p className="rounded-lg bg-amber-50 px-3 py-2 text-sm text-amber-800">
              {windows.syncDays !== params.cdays
                ? `Sync conflicts limited to the last ${windows.syncDays} days (log retention); `
                : `Sync conflicts cover the requested ${params.cdays} days; `}
              {windows.csvDays !== params.cdays
                ? `CSV-import conflicts limited to the last ${windows.csvDays} days (audit retention).`
                : `CSV-import conflicts cover the requested ${params.cdays} days.`}
            </p>
          ) : null}
          {conflicts.groups.length === 0 ? (
            <p className="rounded-lg bg-emerald-50 px-3 py-2 text-sm text-emerald-700">
              No barcode conflicts in this window.
            </p>
          ) : (
            <div className="overflow-x-auto">
              <table className="w-full min-w-[900px] border-collapse text-left text-sm">
                <thead>
                  <tr className="border-b border-slate-200 bg-slate-50">
                    <th className="p-2 font-semibold">UPC</th>
                    <th className="p-2 font-semibold">Item ids involved</th>
                    <th className="p-2 font-semibold">Now held by</th>
                    <th className="p-2 font-semibold">Events</th>
                    <th className="p-2 font-semibold">First seen</th>
                    <th className="p-2 font-semibold">Last seen</th>
                  </tr>
                </thead>
                <tbody>
                  {conflicts.groups.map((g) => (
                    <tr key={g.barcode} className="border-b border-slate-100 align-top">
                      <td className="p-2 font-mono text-xs">
                        {g.barcode}
                        <Link
                          href={`/admin/activity?q=${encodeURIComponent(g.barcode)}`}
                          className="block text-slate-500 hover:text-slate-800"
                        >
                          activity
                        </Link>
                      </td>
                      <td className="p-2 font-mono text-xs">
                        <span className="flex flex-wrap gap-x-3 gap-y-1">
                          {g.itemIds.map((id) => (
                            <ItemLink key={id} id={id} />
                          ))}
                        </span>
                      </td>
                      <td className="p-2 text-xs">
                        {g.holderId ? (
                          <>
                            <span className="font-mono">
                              <ItemLink id={g.holderId} />
                            </span>
                            <span className="block text-slate-600">{g.holderName}</span>
                          </>
                        ) : (
                          <span className="text-slate-400">no product</span>
                        )}
                      </td>
                      <td className="p-2 text-xs text-slate-700">
                        {g.count.toLocaleString()} total
                        <span className="block text-slate-500">
                          {[
                            g.reassigned ? `${g.reassigned} reassigned` : null,
                            g.merged ? `${g.merged} merged` : null,
                            g.skippedStale ? `${g.skippedStale} skipped stale` : null,
                          ]
                            .filter(Boolean)
                            .join(" · ")}
                        </span>
                      </td>
                      <td className="whitespace-nowrap p-2 font-mono text-xs text-slate-600">{formatUtc(g.firstSeen)}</td>
                      <td className="whitespace-nowrap p-2 font-mono text-xs text-slate-600">
                        {formatUtc(g.lastSeen)}
                        <span className="block text-slate-400">{formatAgo(g.lastSeen)}</span>
                      </td>
                    </tr>
                  ))}
                </tbody>
              </table>
            </div>
          )}
          {conflictPages > 1 ? (
            <nav className="flex items-center justify-between text-sm" aria-label="Barcode conflict pages">
              <span className="text-slate-600">
                Page {params.cpage} of {conflictPages}
              </span>
              <div className="flex gap-2">
                {params.cpage > 1 ? (
                  <Link href={buildQuery({ ...params, cpage: params.cpage - 1 }, "#barcode-conflicts")} className={pagerClass}>
                    Previous
                  </Link>
                ) : null}
                {params.cpage < conflictPages ? (
                  <Link href={buildQuery({ ...params, cpage: params.cpage + 1 }, "#barcode-conflicts")} className={pagerClass}>
                    Next
                  </Link>
                ) : null}
              </div>
            </nav>
          ) : null}
        </section>

        {/* Price <= 0 */}
        <section id="zero-price" className="scroll-mt-20 space-y-3">
          <div>
            <h2 className="text-lg font-bold">
              Products priced $0 or less{" "}
              <span className="text-sm font-medium text-slate-500">({nonPositive.total.toLocaleString()})</span>
            </h2>
            <p className="text-sm text-slate-600">
              The kiosk shows these as $0.00. Some are intentional in NetSuite (service or unpriced
              items); the rest need a price there.
              {nonPositive.total > PRODUCT_LIST_CAP ? ` Showing the first ${PRODUCT_LIST_CAP} by name.` : ""}
            </p>
          </div>
          {nonPositive.rows.length === 0 ? (
            <p className="rounded-lg bg-emerald-50 px-3 py-2 text-sm text-emerald-700">None.</p>
          ) : (
            <ProductTable rows={nonPositive.rows} />
          )}
        </section>

        {/* Not seen in N days */}
        <section id="not-seen" className="scroll-mt-20 space-y-3">
          <div>
            <h2 className="text-lg font-bold">
              Not seen in {params.days} days{" "}
              <span className="text-sm font-medium text-slate-500">({notSeen.total.toLocaleString()})</span>
            </h2>
            <p className="text-sm text-slate-600">
              Products no sync or CSV import has sent since {formatUtc(msToIso(notSeen.cutoffMs))}. The
              sync is a delta (only changed items are sent), so an unchanged item also lands here; a
              NetSuite compare tells you which ones are really gone. Items present before 1.2 start
              from the upgrade time, so this list stays empty for the first {params.days} days after
              upgrading. Oldest first
              {notSeen.total > PRODUCT_LIST_CAP ? `, first ${PRODUCT_LIST_CAP} shown` : ""}.
            </p>
          </div>
          <form method="get" action="/admin/data-quality#not-seen" className="flex flex-wrap items-end gap-3 rounded-xl border border-slate-200 bg-slate-50 p-4">
            <input type="hidden" name="cdays" value={params.cdays} />
            {params.cq ? <input type="hidden" name="cq" value={params.cq} /> : null}
            {params.history ? <input type="hidden" name="history" value={params.history} /> : null}
            <label className="block w-40">
              <span className={labelClass}>Days (N)</span>
              <input type="number" name="days" min={1} max={3650} defaultValue={params.days} className={inputClass} />
            </label>
            <button type="submit" className={buttonClass}>
              Apply
            </button>
          </form>
          {notSeen.rows.length === 0 ? (
            <p className="rounded-lg bg-emerald-50 px-3 py-2 text-sm text-emerald-700">
              Every product was written in the last {params.days} days.
            </p>
          ) : (
            <ProductTable rows={notSeen.rows} showLastSeen />
          )}
        </section>

        {/* Price history */}
        <section id="price-history" className="scroll-mt-20 space-y-3">
          <div>
            <h2 className="text-lg font-bold">
              Recent price changes{" "}
              <span className="text-sm font-medium text-slate-500">({history.total.toLocaleString()})</span>
            </h2>
            <p className="text-sm text-slate-600">
              Every retail or wholesale change written by a sync or CSV import, newest first. History
              starts with version 1.2 and is never pruned.
            </p>
          </div>
          <form method="get" action="/admin/data-quality#price-history" className="flex flex-wrap items-end gap-3 rounded-xl border border-slate-200 bg-slate-50 p-4">
            <input type="hidden" name="days" value={params.days} />
            <input type="hidden" name="cdays" value={params.cdays} />
            {params.cq ? <input type="hidden" name="cq" value={params.cq} /> : null}
            <label className="block w-64">
              <span className={labelClass}>NetSuite id or barcode</span>
              <input name="history" defaultValue={params.history ?? ""} className={inputClass} placeholder="Exact match" />
            </label>
            <button type="submit" className={buttonClass}>
              Filter
            </button>
            {params.history ? (
              <Link href={buildQuery({ ...params, history: null, hpage: 1 }, "#price-history")} className="pb-2 text-sm text-slate-600 hover:text-slate-900">
                Clear
              </Link>
            ) : null}
          </form>
          {history.rows.length === 0 ? (
            <p className="rounded-lg bg-slate-50 px-3 py-2 text-sm text-slate-600">
              No price changes{params.history ? ` for “${params.history}”` : ""} recorded yet.
            </p>
          ) : (
            <div className="overflow-x-auto">
              <table className="w-full min-w-[900px] border-collapse text-left text-sm">
                <thead>
                  <tr className="border-b border-slate-200 bg-slate-50">
                    <th className="p-2 font-semibold">Changed</th>
                    <th className="p-2 font-semibold">NetSuite id</th>
                    <th className="p-2 font-semibold">Barcode</th>
                    <th className="p-2 font-semibold">Name</th>
                    <th className="p-2 font-semibold">Retail</th>
                    <th className="p-2 font-semibold">Wholesale</th>
                    <th className="p-2 font-semibold">Source</th>
                  </tr>
                </thead>
                <tbody>
                  {history.rows.map((h) => {
                    const retailChanged = h.oldPrice !== h.newPrice;
                    const wholesaleChanged = h.oldWholesale !== h.newWholesale;
                    return (
                      <tr key={h.id} className="border-b border-slate-100 align-top">
                        <td className="whitespace-nowrap p-2 font-mono text-xs text-slate-600">
                          {formatUtc(msToIso(h.changedAt))}
                          <span className="block text-slate-400">{formatAgo(msToIso(h.changedAt))}</span>
                        </td>
                        <td className="p-2 font-mono text-xs">
                          <ItemLink id={h.productId} />
                          <Link
                            href={buildQuery({ ...params, history: h.productId, hpage: 1 }, "#price-history")}
                            className="block text-slate-500 hover:text-slate-800"
                          >
                            history
                          </Link>
                        </td>
                        <td className="p-2 font-mono text-xs">{h.barcode}</td>
                        <td className="p-2">{h.name ?? <span className="text-slate-400">not in catalog</span>}</td>
                        <td className={`whitespace-nowrap p-2 tabular-nums ${retailChanged ? "font-semibold" : "text-slate-400"}`}>
                          {money(h.oldPrice)} → {money(h.newPrice)}
                        </td>
                        <td className={`whitespace-nowrap p-2 tabular-nums ${wholesaleChanged ? "font-semibold" : "text-slate-400"}`}>
                          {money(h.oldWholesale)} → {money(h.newWholesale)}
                        </td>
                        <td className="p-2 text-xs">
                          <span className="inline-block rounded-full bg-slate-100 px-2 py-0.5 font-semibold text-slate-700">
                            {h.source}
                          </span>
                        </td>
                      </tr>
                    );
                  })}
                </tbody>
              </table>
            </div>
          )}
          {historyPages > 1 ? (
            <nav className="flex items-center justify-between text-sm" aria-label="Price history pages">
              <span className="text-slate-600">
                Page {params.hpage} of {historyPages}
              </span>
              <div className="flex gap-2">
                {params.hpage > 1 ? (
                  <Link href={buildQuery({ ...params, hpage: params.hpage - 1 }, "#price-history")} className={pagerClass}>
                    Previous
                  </Link>
                ) : null}
                {params.hpage < historyPages ? (
                  <Link href={buildQuery({ ...params, hpage: params.hpage + 1 }, "#price-history")} className={pagerClass}>
                    Next
                  </Link>
                ) : null}
              </div>
            </nav>
          ) : null}
        </section>
      </div>
    </main>
  );
}
