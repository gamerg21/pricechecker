import Link from "next/link";
import { requireAdminSession } from "@/lib/admin-audit";
import { getRouteHealth, type DailyPoint } from "@/lib/api-activity-repository";
import { getLastCompareSummary } from "@/lib/app-settings-repository";
import { getHealthReport } from "@/lib/health";
import { countProductsCreatedInLastDays, getProductCount } from "@/lib/products-repository";
import { formatAgo, formatUtc } from "./_components/admin-nav";

export const dynamic = "force-dynamic";

const SYNC_ROUTE = "/api/sync/products";

const adminLinks = [
  {
    href: "/admin/products",
    title: "Products",
    description: "Browse and search the local product catalog.",
  },
  {
    href: "/admin/data-quality",
    title: "Data quality",
    description: "Barcode conflicts, $0 prices, stale items, price history, NetSuite compare.",
  },
  {
    href: "/admin/upload",
    title: "CSV Import",
    description: "Upload product CSV files into the local product catalog.",
  },
  {
    href: "/admin/activity",
    title: "Activity log",
    description: "Filter, inspect, and export sync calls and admin actions.",
  },
  {
    href: "/admin/sync-errors",
    title: "Sync errors",
    description: "Rejected NetSuite items grouped by item id, with reasons.",
  },
  {
    href: "/admin/settings",
    title: "Settings",
    description: "Kiosk branding and behavior, and activity log retention.",
  },
];

function Tile({
  label,
  value,
  hint,
  tone = "default",
  href,
}: {
  label: string;
  value: string;
  hint?: string;
  tone?: "default" | "good" | "bad" | "warn";
  href?: string;
}) {
  const toneClass =
    tone === "good"
      ? "text-emerald-700"
      : tone === "bad"
        ? "text-rose-700"
        : tone === "warn"
          ? "text-amber-700"
          : "text-slate-900";
  const body = (
    <>
      <p className="text-xs font-semibold uppercase tracking-wide text-slate-500">{label}</p>
      <p className={`mt-1 text-2xl font-bold tabular-nums ${toneClass}`}>{value}</p>
      {hint ? <p className="mt-1 text-xs text-slate-500">{hint}</p> : null}
    </>
  );
  const cls = "block rounded-xl border border-slate-200 bg-slate-50 p-4";
  return href ? (
    <Link href={href} className={`${cls} transition hover:border-slate-300 hover:bg-white`}>
      {body}
    </Link>
  ) : (
    <div className={cls}>{body}</div>
  );
}

/** Small inline-SVG bar chart; each series gets its own scale so rare errors stay visible. */
function DailyBars({
  points,
  series,
  color,
  title,
}: {
  points: DailyPoint[];
  series: "success" | "error";
  color: string;
  title: string;
}) {
  const width = 560;
  const height = 120;
  const pad = { top: 16, bottom: 20, left: 4, right: 4 };
  const max = Math.max(1, ...points.map((p) => p[series]));
  const slot = (width - pad.left - pad.right) / points.length;
  const barW = Math.max(4, slot * 0.7);
  const innerH = height - pad.top - pad.bottom;
  const total = points.reduce((sum, p) => sum + p[series], 0);

  return (
    <figure className="rounded-xl border border-slate-200 bg-white p-4">
      <figcaption className="mb-2 flex items-baseline justify-between text-sm">
        <span className="font-semibold text-slate-800">{title}</span>
        <span className="text-xs text-slate-500">
          {total.toLocaleString()} total · max {max.toLocaleString()}/day
        </span>
      </figcaption>
      <svg
        viewBox={`0 0 ${width} ${height}`}
        className="h-32 w-full"
        role="img"
        aria-label={`${title}, last ${points.length} days`}
      >
        <line
          x1={pad.left}
          x2={width - pad.right}
          y1={height - pad.bottom}
          y2={height - pad.bottom}
          stroke="#cbd5e1"
        />
        {points.map((p, i) => {
          const v = p[series];
          const h = v === 0 ? 0 : Math.max(2, (v / max) * innerH);
          const x = pad.left + i * slot + (slot - barW) / 2;
          const y = height - pad.bottom - h;
          const showLabel = i === 0 || i === points.length - 1 || i % 7 === 0;
          return (
            <g key={p.day}>
              <rect x={x} y={y} width={barW} height={h} rx={2} fill={color}>
                <title>{`${p.day}: ${v.toLocaleString()}`}</title>
              </rect>
              {v > 0 && points.length <= 31 ? (
                <text
                  x={x + barW / 2}
                  y={y - 3}
                  textAnchor="middle"
                  fontSize="9"
                  fill="#475569"
                >
                  {v >= 1000 ? `${(v / 1000).toFixed(1)}k` : v}
                </text>
              ) : null}
              {showLabel ? (
                <text
                  x={x + barW / 2}
                  y={height - 6}
                  textAnchor="middle"
                  fontSize="9"
                  fill="#64748b"
                >
                  {p.day.slice(5)}
                </text>
              ) : null}
            </g>
          );
        })}
      </svg>
    </figure>
  );
}

export default async function AdminHomePage() {
  await requireAdminSession();
  const health = getRouteHealth(SYNC_ROUTE, 14);
  const productTotal = getProductCount();
  const newProducts7d = countProductsCreatedInLastDays(7);
  const errorRatePct = (health.errorRate24h * 100).toFixed(2);
  const staleMs = health.msSinceLastSuccess ?? Infinity;
  const syncTone = staleMs > 6 * 60 * 60 * 1000 ? "bad" : staleMs > 60 * 60 * 1000 ? "warn" : "good";
  const healthReport = await getHealthReport();
  const compare = getLastCompareSummary();
  const compareIssues = compare
    ? compare.counts.missingLocally + compare.counts.localNotInExport + compare.counts.barcodeMismatches
    : 0;

  return (
    <main className="p-4 text-slate-900 sm:p-6">
      <div className="mx-auto max-w-6xl space-y-6 rounded-xl bg-white p-6 shadow">
        <header className="flex flex-col gap-3 border-b border-slate-200 pb-4 sm:flex-row sm:items-start sm:justify-between">
          <div>
            <h1 className="text-2xl font-bold">Admin</h1>
            <p className="text-sm text-slate-600">
              Celigo → NetSuite sync health, catalog size, and admin tools. Times are UTC.
            </p>
          </div>
        </header>

        <section className="grid gap-4 sm:grid-cols-2 lg:grid-cols-4">
          <Tile
            label="Health"
            value={healthReport.status}
            hint={healthReport.reasons.join("; ") || "Sync fresh, error rate normal"}
            tone={healthReport.status === "ok" ? "good" : healthReport.status === "degraded" ? "warn" : "bad"}
            href="/api/health"
          />
          <Tile
            label="Syncs OK (24h)"
            value={health.ok24h.toLocaleString()}
            tone="good"
            href={`/admin/activity?route=${encodeURIComponent(SYNC_ROUTE)}&level=success`}
          />
          <Tile
            label="Sync errors (24h)"
            value={health.error24h.toLocaleString()}
            tone={health.error24h > 0 ? "bad" : "default"}
            href="/admin/sync-errors"
          />
          <Tile
            label="Error rate (24h)"
            value={`${errorRatePct}%`}
            tone={health.errorRate24h > 0.05 ? "bad" : health.errorRate24h > 0.01 ? "warn" : "default"}
          />
          <Tile
            label="Last successful sync"
            value={formatAgo(health.lastSuccessAt)}
            hint={formatUtc(health.lastSuccessAt)}
            tone={syncTone}
          />
          <Tile
            label="Products"
            value={productTotal.toLocaleString()}
            href="/admin/products"
          />
          <Tile
            label="New products (7d)"
            value={newProducts7d.toLocaleString()}
            hint="First-seen since tracking began"
          />
          <Tile
            label="Last NetSuite compare"
            value={compare ? formatAgo(compare.comparedAt) : "never"}
            hint={
              compare
                ? `${compare.counts.missingLocally.toLocaleString()} missing locally · ${compare.counts.localNotInExport.toLocaleString()} not in export`
                : "Upload a full export on Data quality"
            }
            tone={!compare ? "warn" : compareIssues > 0 ? "warn" : "good"}
            href="/admin/data-quality#compare"
          />
        </section>

        <section className="grid gap-4 lg:grid-cols-2">
          <DailyBars
            points={health.daily}
            series="success"
            color="#059669"
            title="Successful syncs per day (UTC)"
          />
          <DailyBars
            points={health.daily}
            series="error"
            color="#e11d48"
            title="Rejected / failed syncs per day (UTC)"
          />
        </section>

        <section className="grid gap-4 md:grid-cols-2 xl:grid-cols-3">
          {adminLinks.map((link) => (
            <Link
              key={link.href}
              href={link.href}
              className="rounded-xl border border-slate-200 bg-slate-50 p-5 transition hover:border-slate-300 hover:bg-white"
            >
              <h2 className="text-lg font-bold text-slate-900">{link.title}</h2>
              <p className="mt-2 text-sm text-slate-600">{link.description}</p>
            </Link>
          ))}
        </section>
      </div>
    </main>
  );
}
