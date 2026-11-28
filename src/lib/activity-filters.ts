import type { ActivityFilters } from "@/lib/api-activity-repository";

export type SearchParamsRecord = Record<string, string | string[] | undefined>;

export function firstParam(v: string | string[] | undefined | null): string {
  return (Array.isArray(v) ? v[0] : v)?.trim() ?? "";
}

/** Parse activity-log filters from page searchParams or URLSearchParams. */
export function parseActivityFilters(sp: SearchParamsRecord | URLSearchParams): ActivityFilters {
  const get = (k: string) =>
    sp instanceof URLSearchParams ? firstParam(sp.get(k)) : firstParam(sp[k]);
  return {
    level: get("level") || null,
    route: get("route") || null,
    status: get("status") || null,
    from: get("from") || null,
    to: get("to") || null,
    q: get("q") || null,
  };
}

export function filtersToQuery(filters: ActivityFilters, extra: Record<string, string> = {}): string {
  const params = new URLSearchParams();
  for (const [k, v] of Object.entries(filters)) {
    if (v) params.set(k, String(v));
  }
  for (const [k, v] of Object.entries(extra)) params.set(k, v);
  const s = params.toString();
  return s ? `?${s}` : "";
}

/** ISO timestamp `days` days before now (kept out of render bodies for the purity lint). */
export function isoDaysAgo(days: number): string {
  return new Date(Date.now() - days * 24 * 60 * 60 * 1000).toISOString();
}
