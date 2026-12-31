import Link from "next/link";
import { FlowcyLogo } from "./brand";
import { FLOWCY_URL, GITHUB_REPO_URL, GitHubIcon } from "./home/ui";
import type { Locale } from "./lib/i18n/config";
import type { SiteMessages } from "./lib/i18n/messages";

const SUPPORT_EMAIL = "support@rxlab.app";

export function SiteFooter({
  locale,
  messages,
}: {
  locale: Locale;
  messages: SiteMessages["footer"];
}) {
  const year = new Date().getFullYear();
  const base = `/${locale}`;

  const links = [
    { href: `${base}/release`, label: messages.releaseNotes },
    { href: `${base}/privacy`, label: messages.privacy },
    { href: `${base}/user-agreement`, label: messages.userAgreement },
  ];

  return (
    <footer className="mt-auto w-full border-t border-[#bccbb4] bg-[#f9f9ff] py-12">
      <div className="mx-auto flex max-w-[1360px] flex-col items-start justify-between gap-6 px-6 md:flex-row md:items-center">
        <div className="flex flex-col gap-1.5">
          <Link
            href={base}
            className="flex items-center gap-2 font-display text-lg font-bold tracking-[-0.04em] text-[#151c27]"
          >
            <FlowcyLogo className="h-7 w-7" />
            <span>Flowcy Desktop</span>
          </Link>
          <a
            href={`mailto:${SUPPORT_EMAIL}`}
            className="text-xs text-[#575e70] transition-colors hover:text-[#151c27] hover:underline underline-offset-4"
          >
            {SUPPORT_EMAIL}
          </a>
        </div>

        <nav className="flex flex-wrap items-center gap-6 text-xs font-medium text-[#575e70]">
          {links.map((link) => (
            <Link
              key={link.href}
              href={link.href}
              className="transition-colors hover:text-[#151c27] hover:underline underline-offset-4"
            >
              {link.label}
            </Link>
          ))}
          <a
            href={`mailto:${SUPPORT_EMAIL}`}
            className="transition-colors hover:text-[#151c27] hover:underline underline-offset-4"
          >
            {messages.support}
          </a>
          <a
            href={FLOWCY_URL}
            target="_blank"
            rel="noreferrer"
            className="transition-colors hover:text-[#151c27] hover:underline underline-offset-4"
          >
            flowcy.dev
          </a>
          <a
            href={GITHUB_REPO_URL}
            target="_blank"
            rel="noreferrer"
            aria-label="Flowcy Desktop on GitHub"
            className="text-[#575e70] transition-colors hover:text-[#151c27]"
          >
            <GitHubIcon className="h-4 w-4" />
          </a>
        </nav>

        <div className="text-xs text-[#575e70]">
          © {year} {messages.copyrightSuffix}
        </div>
      </div>
    </footer>
  );
}
