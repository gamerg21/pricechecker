import { PROJECT_LICENSE, PROJECT_LINKS, releaseUrl } from "@/lib/project-links";

const LINKS = [
  { href: PROJECT_LINKS.repo, label: "Source code" },
  { href: PROJECT_LINKS.changelog, label: "Changelog" },
  { href: PROJECT_LINKS.issues, label: "Report an issue" },
  { href: PROJECT_LINKS.license, label: `${PROJECT_LICENSE} License` },
];

function ExternalLink({ href, className, children }: { href: string; className: string; children: React.ReactNode }) {
  return (
    <a href={href} target="_blank" rel="noopener noreferrer" className={className}>
      {children}
      <span className="sr-only"> (opens in a new tab)</span>
    </a>
  );
}

/** Page footer shared by all admin pages, in normal document flow below the content. */
export function AdminFooter({ version }: { version: string }) {
  return (
    <footer className="border-t border-slate-800 bg-slate-900 text-sm text-slate-400">
      <div className="mx-auto flex max-w-7xl flex-col gap-3 px-4 py-4 pb-[max(1rem,env(safe-area-inset-bottom))] sm:flex-row sm:items-center sm:justify-between sm:px-6">
        <p className="flex flex-wrap items-center gap-x-2 gap-y-1">
          <span className="font-semibold text-slate-200">Price Checker</span>
          <span aria-hidden className="text-slate-600">
            ·
          </span>
          <ExternalLink
            href={releaseUrl(version)}
            className="rounded-sm text-slate-400 underline-offset-4 hover:text-white hover:underline focus-visible:outline-2 focus-visible:outline-offset-2 focus-visible:outline-sky-500"
          >
            Version {version}
          </ExternalLink>
        </p>

        <nav aria-label="Project">
          <ul className="flex flex-wrap gap-x-5 gap-y-2">
            {LINKS.map((link) => (
              <li key={link.href}>
                <ExternalLink
                  href={link.href}
                  className="rounded-sm text-slate-400 underline-offset-4 hover:text-white hover:underline focus-visible:outline-2 focus-visible:outline-offset-2 focus-visible:outline-sky-500"
                >
                  {link.label}
                </ExternalLink>
              </li>
            ))}
          </ul>
        </nav>
      </div>
    </footer>
  );
}
