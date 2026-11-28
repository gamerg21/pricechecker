"use client";

import Link from "next/link";
import { useRef, useState } from "react";
import type { CompareSummary } from "@/lib/app-settings-repository";
import { csvLine } from "@/lib/csv-writer";
import type { CompareCell, CompareList } from "@/lib/netsuite-compare";

/** Rows rendered per list; the CSV download always has every row. */
const DISPLAY_CAP = 200;

type CompareResponse = { summary: CompareSummary; lists: CompareList[] };

type State =
  | { status: "idle" }
  | { status: "running"; fileName: string }
  | { status: "done"; report: CompareResponse }
  | { status: "error"; message: string };

function formatCell(value: CompareCell, numeric?: boolean): string {
  if (value == null || value === "") return "—";
  if (numeric && typeof value === "number") return value.toLocaleString("en-US", { maximumFractionDigits: 4 });
  return String(value);
}

function downloadCsv(list: CompareList, sourceName: string) {
  const header = csvLine(list.columns.map((c) => c.key));
  const body = list.rows.map((row) => csvLine(list.columns.map((c) => row[c.key]))).join("");
  // BOM so spreadsheet apps detect UTF-8.
  const blob = new Blob(["﻿", header, body], { type: "text/csv;charset=utf-8" });
  const url = URL.createObjectURL(blob);
  const a = document.createElement("a");
  const base = sourceName.replace(/\.csv$/i, "").replace(/[^A-Za-z0-9._-]+/g, "_").slice(0, 60);
  a.href = url;
  a.download = `compare-${list.key}-${base || "export"}.csv`;
  document.body.appendChild(a);
  a.click();
  a.remove();
  URL.revokeObjectURL(url);
}

export function CompareClient({
  lastSummary,
  maxBytes,
  netsuiteUrlTemplate,
  idPlaceholder,
}: {
  lastSummary: CompareSummary | null;
  maxBytes: number;
  netsuiteUrlTemplate: string | null;
  idPlaceholder: string;
}) {
  const [state, setState] = useState<State>({ status: "idle" });
  const inputRef = useRef<HTMLInputElement | null>(null);

  const linkFor = (id: string) =>
    netsuiteUrlTemplate ? netsuiteUrlTemplate.replace(idPlaceholder, encodeURIComponent(id)) : null;

  async function run(file: File) {
    if (!file.name.toLowerCase().endsWith(".csv")) {
      setState({ status: "error", message: "Please select a .csv file." });
      return;
    }
    if (file.size > maxBytes) {
      setState({ status: "error", message: `File too large (max ${maxBytes / 1024 / 1024} MB).` });
      return;
    }
    setState({ status: "running", fileName: file.name });
    const form = new FormData();
    form.append("file", file);
    try {
      const res = await fetch("/api/admin/compare-csv", { method: "POST", body: form });
      const body = await res.json().catch(() => ({}));
      if (!res.ok) {
        setState({ status: "error", message: body.error ?? `Compare failed (${res.status})` });
        return;
      }
      setState({ status: "done", report: body as CompareResponse });
    } catch {
      setState({ status: "error", message: "Compare failed. Check server connectivity." });
    }
  }

  const report = state.status === "done" ? state.report : null;
  const summary = report?.summary ?? null;
  const notInExportShare =
    summary && summary.localProducts > 0 ? summary.counts.localNotInExport / summary.localProducts : 0;

  return (
    <main className="p-4 text-slate-900 sm:p-6">
      <div className="mx-auto max-w-7xl space-y-6 rounded-xl bg-white p-6 shadow">
        <header className="flex flex-col gap-3 border-b border-slate-200 pb-4 sm:flex-row sm:items-start sm:justify-between">
          <div>
            <h1 className="text-2xl font-bold">NetSuite compare report</h1>
            <p className="text-sm text-slate-600">
              Upload a <strong>full</strong> NetSuite export of every item that should be in the
              catalog (same CSV format as{" "}
              <Link href="/admin/upload" className="text-sky-700 underline-offset-2 hover:underline">
                CSV import
              </Link>
              ). This is a dry run: nothing is written to the catalog. Only the latest summary is
              kept.
            </p>
          </div>
          <Link
            href="/admin/data-quality"
            className="shrink-0 rounded-lg border border-slate-300 px-3 py-1.5 text-sm font-semibold text-slate-700 hover:bg-slate-50"
          >
            ← Data quality
          </Link>
        </header>

        <section className="flex flex-col gap-3 rounded-xl border border-slate-200 bg-slate-50 p-4 sm:flex-row sm:items-center">
          <input
            ref={inputRef}
            type="file"
            accept=".csv"
            className="hidden"
            onChange={(e) => {
              const file = e.target.files?.[0];
              if (file) void run(file);
              e.target.value = "";
            }}
          />
          <button
            type="button"
            disabled={state.status === "running"}
            onClick={() => inputRef.current?.click()}
            className="rounded-lg bg-slate-900 px-4 py-2 text-sm font-semibold text-white hover:bg-slate-800 disabled:cursor-not-allowed disabled:opacity-60"
          >
            {state.status === "running" ? `Comparing ${state.fileName}…` : "Choose export CSV and compare"}
          </button>
          <p className="text-xs text-slate-500">
            Max {maxBytes / 1024 / 1024} MB. Takes a few seconds for ~40k rows.
            {lastSummary && !report ? (
              <>
                {" "}
                Last compared {lastSummary.comparedAt.replace("T", " ").slice(0, 19)}Z (
                {lastSummary.fileName}).
              </>
            ) : null}
          </p>
        </section>

        {state.status === "error" ? (
          <p role="alert" className="rounded-lg bg-rose-50 px-3 py-2 text-sm text-rose-700">
            {state.message}
          </p>
        ) : null}

        {summary && report ? (
          <>
            <section className="space-y-2">
              <p className="text-sm text-slate-600">
                <span className="font-semibold text-slate-900">{summary.fileName}</span> ·{" "}
                {summary.exportRows.toLocaleString()} data rows · {summary.exportIds.toLocaleString()} distinct
                ids
                {summary.duplicateIdRows > 0 ? ` (${summary.duplicateIdRows.toLocaleString()} repeated-id rows)` : ""} ·{" "}
                {summary.localProducts.toLocaleString()} local products ·{" "}
                {summary.exportZeroPriceRows.toLocaleString()} rows priced $0 · took {summary.durationMs} ms
              </p>
              {notInExportShare > 0.1 ? (
                <p className="rounded-lg bg-amber-50 px-3 py-2 text-sm text-amber-800">
                  {(notInExportShare * 100).toFixed(0)}% of local products are not in this export. If
                  the export is filtered (not every active item), the &ldquo;local but not in the
                  export&rdquo; list is inflated.
                </p>
              ) : null}
              <div className="grid gap-3 sm:grid-cols-3 lg:grid-cols-7">
                {report.lists.map((list) => (
                  <a
                    key={list.key}
                    href={`#${list.key}`}
                    className="block rounded-xl border border-slate-200 bg-slate-50 p-3 transition hover:border-slate-300 hover:bg-white"
                  >
                    <p className="text-xs font-semibold uppercase tracking-wide text-slate-500">{list.title}</p>
                    <p
                      className={`mt-1 text-2xl font-bold tabular-nums ${
                        list.total > 0 ? "text-amber-700" : "text-emerald-700"
                      }`}
                    >
                      {list.total.toLocaleString()}
                    </p>
                  </a>
                ))}
              </div>
            </section>

            {report.lists.map((list) => (
              <section key={list.key} id={list.key} className="scroll-mt-20 space-y-2">
                <div className="flex flex-col gap-2 sm:flex-row sm:items-end sm:justify-between">
                  <div>
                    <h2 className="text-lg font-bold">
                      {list.title}{" "}
                      <span className="text-sm font-medium text-slate-500">({list.total.toLocaleString()})</span>
                    </h2>
                    <p className="text-sm text-slate-600">{list.description}</p>
                  </div>
                  {list.total > 0 ? (
                    <button
                      type="button"
                      onClick={() => downloadCsv(list, summary.fileName)}
                      className="shrink-0 rounded-lg border border-slate-300 px-3 py-1.5 text-sm font-semibold text-slate-700 hover:bg-slate-100"
                    >
                      Download CSV ({list.rows.length.toLocaleString()} rows)
                    </button>
                  ) : null}
                </div>
                {list.truncated ? (
                  <p className="text-xs text-amber-700">
                    List capped at {list.rows.length.toLocaleString()} rows; the count above is the full total.
                  </p>
                ) : null}
                {list.total === 0 ? (
                  <p className="rounded-lg bg-emerald-50 px-3 py-2 text-sm text-emerald-700">None.</p>
                ) : (
                  <div className="overflow-x-auto">
                    <table className="w-full min-w-[800px] border-collapse text-left text-sm">
                      <thead>
                        <tr className="border-b border-slate-200 bg-slate-50">
                          {list.columns.map((c) => (
                            <th key={c.key} className="p-2 font-semibold">
                              {c.label}
                            </th>
                          ))}
                        </tr>
                      </thead>
                      <tbody>
                        {list.rows.slice(0, DISPLAY_CAP).map((row, i) => (
                          <tr key={i} className="border-b border-slate-100 align-top">
                            {list.columns.map((c) => {
                              const v = row[c.key];
                              const href = list.idColumns.includes(c.key) && v != null ? linkFor(String(v)) : null;
                              return (
                                <td
                                  key={c.key}
                                  className={`p-2 ${c.numeric ? "tabular-nums" : ""} ${
                                    /id|barcode|upc|holder/i.test(c.key) ? "font-mono text-xs" : ""
                                  }`}
                                >
                                  {href ? (
                                    <a
                                      href={href}
                                      target="_blank"
                                      rel="noreferrer"
                                      className="font-semibold text-sky-700 underline-offset-2 hover:underline"
                                    >
                                      {String(v)}
                                    </a>
                                  ) : (
                                    formatCell(v, c.numeric)
                                  )}
                                </td>
                              );
                            })}
                          </tr>
                        ))}
                      </tbody>
                    </table>
                    {list.total > DISPLAY_CAP ? (
                      <p className="mt-2 text-xs text-slate-500">
                        Showing the first {DISPLAY_CAP} of {list.total.toLocaleString()}. Download the CSV for
                        the full list.
                      </p>
                    ) : null}
                  </div>
                )}
              </section>
            ))}
          </>
        ) : null}
      </div>
    </main>
  );
}
