import { requireAdminSession } from "@/lib/admin-audit";
import { firstParam, type SearchParamsRecord } from "@/lib/activity-filters";
import {
  getUserSignInStats,
  listUsers,
  MIN_PASSWORD_LENGTH,
} from "@/lib/users-repository";
import { formatAgo, formatUtc } from "../_components/admin-nav";
import { addUserAction, removeUserAction, resetPasswordAction } from "./actions";

export const dynamic = "force-dynamic";

const inputClass =
  "w-full rounded-lg border border-slate-300 bg-white px-3 py-2 text-sm shadow-sm focus:border-slate-500 focus:outline-none focus:ring-2 focus:ring-slate-200";
const buttonClass =
  "rounded-lg bg-slate-900 px-4 py-2 text-sm font-semibold text-white hover:bg-slate-800";
const secondaryButtonClass =
  "rounded-lg border border-slate-300 bg-white px-3 py-1.5 text-sm font-semibold text-slate-700 hover:bg-slate-50";

const MESSAGES: Record<string, { tone: "ok" | "error"; text: (user: string) => string }> = {
  added: { tone: "ok", text: (u) => `Added admin user “${u}”.` },
  password_reset: { tone: "ok", text: (u) => `Password updated for “${u}”.` },
  removed: { tone: "ok", text: (u) => `Removed admin user “${u}”. Their session ends on their next page load.` },
  username_invalid: {
    tone: "error",
    text: () => "Usernames are 3–50 characters: letters, numbers, and . _ @ - only.",
  },
  username_taken: { tone: "error", text: (u) => `A user named “${u}” already exists.` },
  password_length: {
    tone: "error",
    text: () => `Passwords must be at least ${MIN_PASSWORD_LENGTH} characters.`,
  },
  password_mismatch: { tone: "error", text: () => "The two passwords didn't match." },
  not_found: { tone: "error", text: (u) => `User “${u}” no longer exists.` },
  cannot_remove_self: {
    tone: "error",
    text: () => "You can't remove the account you're signed in with.",
  },
  last_user: { tone: "error", text: () => "You can't remove the last admin user." },
  confirm_mismatch: {
    tone: "error",
    text: (u) => `To remove “${u}”, type the username exactly to confirm.`,
  },
};

export default async function AdminUsersPage({
  searchParams,
}: {
  searchParams: Promise<SearchParamsRecord>;
}) {
  const { username: me } = await requireAdminSession();
  const sp = await searchParams;
  const status = firstParam(sp.status);
  const statusUser = firstParam(sp.user);
  const message = status ? MESSAGES[status] : undefined;

  const users = listUsers();
  const stats = getUserSignInStats();
  const onlyOne = users.length <= 1;

  return (
    <main className="p-4 text-slate-900 sm:p-6">
      <div className="mx-auto max-w-5xl space-y-6 rounded-xl bg-white p-6 shadow">
        <header className="border-b border-slate-200 pb-4">
          <h1 className="text-2xl font-bold">Users</h1>
          <p className="text-sm text-slate-600">
            Accounts that can sign in to this admin panel. All admins have the same access. Changes
            are recorded in the activity log. Times are UTC.
          </p>
        </header>

        {message ? (
          <p
            role="status"
            className={`rounded-lg px-3 py-2 text-sm ${
              message.tone === "ok" ? "bg-emerald-50 text-emerald-800" : "bg-rose-50 text-rose-700"
            }`}
          >
            {message.text(statusUser)}
          </p>
        ) : null}

        <section className="space-y-3">
          <h2 className="text-lg font-bold">
            Admin users <span className="text-sm font-medium text-slate-500">({users.length})</span>
          </h2>
          <ul className="divide-y divide-slate-200 rounded-xl border border-slate-200">
            {users.map((u) => {
              const s = stats.get(u.username);
              const isMe = u.username === me;
              return (
                <li key={u.id} className="space-y-3 p-4">
                  <div className="flex flex-wrap items-start justify-between gap-3">
                    <div>
                      <p className="font-semibold">
                        {u.username}
                        {isMe ? (
                          <span className="ml-2 rounded-full bg-sky-100 px-2 py-0.5 text-xs font-semibold text-sky-800">
                            you
                          </span>
                        ) : null}
                      </p>
                      <dl className="mt-1 grid gap-x-6 gap-y-0.5 text-xs text-slate-600 sm:grid-cols-3">
                        <div>
                          <dt className="inline font-semibold">Created </dt>
                          <dd className="inline font-mono">{formatUtc(u.created_at)}</dd>
                        </div>
                        <div>
                          <dt className="inline font-semibold">Last sign-in </dt>
                          <dd className="inline" title={s?.lastLoginAt ? formatUtc(s.lastLoginAt) : undefined}>
                            {s?.lastLoginAt ? formatAgo(s.lastLoginAt) : "none recorded"}
                            {s?.lastLoginIp ? <span className="text-slate-400"> · {s.lastLoginIp}</span> : null}
                          </dd>
                        </div>
                        <div>
                          <dt className="inline font-semibold">Failed sign-ins (30d) </dt>
                          <dd className={`inline ${s?.failedLast30d ? "font-semibold text-amber-700" : ""}`}>
                            {s?.failedLast30d ?? 0}
                          </dd>
                        </div>
                      </dl>
                    </div>
                  </div>

                  <div className="flex flex-wrap gap-2">
                    <details className="group w-full sm:w-auto">
                      <summary className={`${secondaryButtonClass} inline-block cursor-pointer list-none`}>
                        {isMe ? "Change my password" : "Reset password"}
                      </summary>
                      <form
                        action={resetPasswordAction}
                        className="mt-3 grid gap-3 rounded-lg border border-slate-200 bg-slate-50 p-3 sm:grid-cols-[1fr_1fr_auto] sm:items-end"
                      >
                        <input type="hidden" name="username" value={u.username} />
                        <label className="block">
                          <span className="mb-1 block text-xs font-semibold text-slate-600">New password</span>
                          <input
                            type="password"
                            name="password"
                            required
                            minLength={MIN_PASSWORD_LENGTH}
                            autoComplete="new-password"
                            className={inputClass}
                          />
                        </label>
                        <label className="block">
                          <span className="mb-1 block text-xs font-semibold text-slate-600">Confirm</span>
                          <input
                            type="password"
                            name="confirm"
                            required
                            minLength={MIN_PASSWORD_LENGTH}
                            autoComplete="new-password"
                            className={inputClass}
                          />
                        </label>
                        <button type="submit" className={buttonClass}>
                          Save password
                        </button>
                        <p className="text-xs text-slate-500 sm:col-span-3">
                          {isMe
                            ? "You'll be signed out and asked to sign in with the new password."
                            : "This signs the user out of any open sessions."}
                        </p>
                      </form>
                    </details>

                    {!isMe && !onlyOne ? (
                      <details className="w-full sm:w-auto">
                        <summary className="inline-block cursor-pointer list-none rounded-lg border border-rose-200 bg-white px-3 py-1.5 text-sm font-semibold text-rose-700 hover:bg-rose-50">
                          Remove
                        </summary>
                        <form
                          action={removeUserAction}
                          className="mt-3 grid gap-3 rounded-lg border border-rose-200 bg-rose-50 p-3 sm:grid-cols-[1fr_auto] sm:items-end"
                        >
                          <input type="hidden" name="username" value={u.username} />
                          <label className="block">
                            <span className="mb-1 block text-xs font-semibold text-rose-800">
                              Type <span className="font-mono">{u.username}</span> to confirm
                            </span>
                            <input
                              type="text"
                              name="confirmName"
                              required
                              autoComplete="off"
                              className={inputClass}
                            />
                          </label>
                          <button
                            type="submit"
                            className="rounded-lg bg-rose-700 px-4 py-2 text-sm font-semibold text-white hover:bg-rose-800"
                          >
                            Remove user
                          </button>
                        </form>
                      </details>
                    ) : null}
                  </div>
                </li>
              );
            })}
          </ul>
        </section>

        <section className="space-y-3 rounded-xl border border-slate-200 bg-slate-50 p-5">
          <h2 className="text-lg font-bold">Add admin user</h2>
          <form action={addUserAction} className="grid gap-3 sm:grid-cols-3">
            <label className="block">
              <span className="mb-1 block text-sm font-semibold">Username</span>
              <input
                type="text"
                name="username"
                required
                minLength={3}
                maxLength={50}
                pattern="[A-Za-z0-9._@\-]{3,50}"
                title="3–50 characters: letters, numbers, and . _ @ -"
                autoComplete="off"
                className={inputClass}
              />
            </label>
            <label className="block">
              <span className="mb-1 block text-sm font-semibold">Password</span>
              <input
                type="password"
                name="password"
                required
                minLength={MIN_PASSWORD_LENGTH}
                autoComplete="new-password"
                className={inputClass}
              />
            </label>
            <label className="block">
              <span className="mb-1 block text-sm font-semibold">Confirm password</span>
              <input
                type="password"
                name="confirm"
                required
                minLength={MIN_PASSWORD_LENGTH}
                autoComplete="new-password"
                className={inputClass}
              />
            </label>
            <div className="sm:col-span-3">
              <button type="submit" className={buttonClass}>
                Add user
              </button>
              <span className="ml-3 text-xs text-slate-500">
                At least {MIN_PASSWORD_LENGTH} characters.
              </span>
            </div>
          </form>
        </section>
      </div>
    </main>
  );
}
