import {
  getActivityStorageStats,
  getLastPruneResult,
} from "@/lib/api-activity-repository";
import {
  DEFAULT_ACTIVITY_RETENTION_ERROR_DAYS,
  DEFAULT_ACTIVITY_RETENTION_SUCCESS_DAYS,
  getActivityRetention,
  MAX_ACTIVITY_RETENTION_DAYS,
  MIN_ACTIVITY_RETENTION_DAYS,
} from "@/lib/app-settings-repository";
import { formatUtc } from "../_components/admin-nav";
import { pruneNowAction, saveRetentionAction } from "./retention-actions";

const inputClass =
  "w-full rounded-lg border border-slate-300 bg-white px-3 py-2 text-sm shadow-sm focus:border-slate-500 focus:outline-none focus:ring-2 focus:ring-slate-200";

const SOURCE_LABEL = { setting: "saved here", env: "from env", default: "default" } as const;

/** Server-rendered retention settings, shown inside the settings page. */
export function RetentionSection({ status }: { status?: string }) {
  const retention = getActivityRetention();
  const stats = getActivityStorageStats();
  const lastPrune = getLastPruneResult();

  return (
    <section id="retention" className="space-y-5 rounded-xl border border-slate-200 bg-slate-50 p-5">
      <div className="space-y-1">
        <h2 className="text-lg font-bold">Activity log retention</h2>
        <p className="text-sm text-slate-600">
          Old activity rows are deleted in small batches, at most about once an hour, after a
          new row is written. Daily sync totals for the dashboard chart are kept separately, so
          deleting rows doesn&apos;t lose that history. Disk space is reused for new rows; the
          database file itself does not shrink (no automatic VACUUM).
        </p>
      </div>

      <dl className="grid gap-2 text-sm sm:grid-cols-3">
        <div className="rounded-lg border border-slate-200 bg-white px-4 py-3">
          <dt className="text-xs font-semibold uppercase tracking-wide text-slate-500">Rows stored</dt>
          <dd className="font-mono">{stats.rowCount.toLocaleString()}</dd>
        </div>
        <div className="rounded-lg border border-slate-200 bg-white px-4 py-3">
          <dt className="text-xs font-semibold uppercase tracking-wide text-slate-500">Oldest row</dt>
          <dd className="font-mono text-xs">{formatUtc(stats.oldestAt)}</dd>
        </div>
        <div className="rounded-lg border border-slate-200 bg-white px-4 py-3">
          <dt className="text-xs font-semibold uppercase tracking-wide text-slate-500">Last prune</dt>
          <dd className="font-mono text-xs">
            {lastPrune
              ? `${formatUtc(lastPrune.at)}: ${(lastPrune.deletedNonError + lastPrune.deletedError).toLocaleString()} deleted${lastPrune.backlogRemaining ? " (more pending)" : ""}`
              : "not since restart"}
          </dd>
        </div>
      </dl>

      {status === "saved" ? (
        <p className="rounded-lg bg-emerald-50 px-3 py-2 text-sm text-emerald-700">Retention saved.</p>
      ) : status === "invalid" ? (
        <p className="rounded-lg bg-rose-50 px-3 py-2 text-sm text-rose-700">
          Enter whole days between {MIN_ACTIVITY_RETENTION_DAYS} and {MAX_ACTIVITY_RETENTION_DAYS}.
        </p>
      ) : status === "pruned" ? (
        <p className="rounded-lg bg-emerald-50 px-3 py-2 text-sm text-emerald-700">
          Prune finished{lastPrune?.backlogRemaining ? "; more rows remain and will be removed in the background" : ""}.
        </p>
      ) : null}

      <form action={saveRetentionAction} className="grid gap-4 sm:grid-cols-2">
        <label className="block">
          <span className="mb-1 block text-sm font-semibold text-slate-900">
            Keep successful / info rows (days)
          </span>
          <input
            type="number"
            name="successDays"
            min={MIN_ACTIVITY_RETENTION_DAYS}
            max={MAX_ACTIVITY_RETENTION_DAYS}
            defaultValue={retention.successDays}
            required
            className={inputClass}
          />
          <span className="mt-1 block text-xs text-slate-500">
            Default {DEFAULT_ACTIVITY_RETENTION_SUCCESS_DAYS}. Current value is{" "}
            {SOURCE_LABEL[retention.source.successDays]}.
          </span>
        </label>
        <label className="block">
          <span className="mb-1 block text-sm font-semibold text-slate-900">
            Keep error rows (days)
          </span>
          <input
            type="number"
            name="errorDays"
            min={MIN_ACTIVITY_RETENTION_DAYS}
            max={MAX_ACTIVITY_RETENTION_DAYS}
            defaultValue={retention.errorDays}
            required
            className={inputClass}
          />
          <span className="mt-1 block text-xs text-slate-500">
            Default {DEFAULT_ACTIVITY_RETENTION_ERROR_DAYS}. Current value is{" "}
            {SOURCE_LABEL[retention.source.errorDays]}.
          </span>
        </label>
        <div className="flex gap-3 sm:col-span-2">
          <button
            type="submit"
            className="rounded-lg bg-slate-900 px-4 py-2 text-sm font-semibold text-white hover:bg-slate-800"
          >
            Save retention
          </button>
          <button
            type="submit"
            formAction={pruneNowAction}
            formNoValidate
            className="rounded-lg border border-slate-300 px-4 py-2 text-sm font-semibold text-slate-700 hover:bg-slate-100"
          >
            Prune now
          </button>
        </div>
      </form>
    </section>
  );
}
