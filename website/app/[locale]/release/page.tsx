import type { Metadata } from "next";
import { notFound } from "next/navigation";
import ReactMarkdown from "react-markdown";
import { AppleIcon, ArrowRightIcon, GITHUB_REPO_URL, GitHubIcon } from "../../home/ui";
import { buildLocaleAlternates, isLocale } from "../../lib/i18n/config";
import { getMessages, type SiteMessages } from "../../lib/i18n/messages";
import {
  getAppReleaseNotes,
  formatPubDate,
  formatSize,
  getLatestRelease,
  type AppReleaseNote,
} from "../../lib/release";
import { SiteFooter } from "../../site-footer";
import { SiteNav } from "../../site-nav";
import { TrackedLink } from "../../tracked-link";

export async function generateMetadata({
  params,
}: {
  params: Promise<{ locale: string }>;
}): Promise<Metadata> {
  const { locale } = await params;
  if (!isLocale(locale)) return {};
  const messages = getMessages(locale);

  return {
    title: messages.meta.releaseTitle,
    description: messages.meta.releaseDescription,
    alternates: buildLocaleAlternates(locale, "/release"),
  };
}

export default async function ReleasePage({
  params,
}: {
  params: Promise<{ locale: string }>;
}) {
  const { locale } = await params;
  if (!isLocale(locale)) notFound();

  const messages = getMessages(locale);
  const [latest, releases] = await Promise.all([
    getLatestRelease(),
    getAppReleaseNotes(),
  ]);

  return (
    <div className="flex min-h-screen flex-col bg-white text-[#151c27]">
      <SiteNav locale={locale} messages={messages.nav} dmgUrl={latest.dmgUrl} />
      <main className="flex-1 pb-24">
        <Header
          latest={releases[0]}
          dmgUrl={latest.dmgUrl}
          copy={messages.releasePage}
        />
        <ReleaseList
          releases={releases}
          latestDmg={latest.dmgUrl}
          copy={messages.releasePage}
        />
      </main>
      <SiteFooter locale={locale} messages={messages.footer} />
    </div>
  );
}

function versionAnchor(release: AppReleaseNote) {
  return `v${release.shortVersionString}`;
}

function stripVersionHeading(markdown: string, version: string) {
  const escaped = version.replace(/[.*+?^${}()|[\]\\]/g, "\\$&");
  return markdown
    .replace(new RegExp(`^\\s*#{1,3}\\s*\\[?v?${escaped}\\b.*(\\r?\\n)+`), "")
    .trim();
}

function Header({
  latest,
  dmgUrl,
  copy,
}: {
  latest: AppReleaseNote | undefined;
  dmgUrl: string;
  copy: SiteMessages["releasePage"];
}) {
  const meta = latest
    ? [formatPubDate(latest.pubDate), formatSize(latest.enclosureSize)].filter(
        Boolean
      )
    : [];

  return (
    <section className="mx-auto max-w-[1360px] px-6 pt-32 pb-14 md:pt-40">
      <span className="inline-flex items-center gap-2 rounded-full border-2 border-[#151c27] bg-[#b4f36b] px-3.5 py-1 font-mono text-xs font-semibold uppercase tracking-[0.14em] text-[#151c27]">
        {copy.eyebrow}
      </span>
      <h1 className="mt-5 max-w-3xl font-display text-5xl font-semibold leading-[1.06] tracking-[-0.04em] text-[#151c27] md:text-7xl">
        {copy.title}
      </h1>
      <p className="mt-5 max-w-2xl text-lg leading-relaxed text-[#434d5e]">
        {copy.lead}
      </p>

      <div className="mt-8 flex flex-wrap items-center gap-3">
        <TrackedLink
          href={latest?.enclosureUrl ?? dmgUrl}
          analyticsEventName="download_button_click"
          analyticsLabel={
            latest ? `Download ${versionAnchor(latest)}` : "Download latest build"
          }
          analyticsLocation="release_header"
          className="inline-flex min-h-[48px] items-center gap-2.5 rounded-full bg-[#151c27] px-6 py-2.5 text-sm font-semibold text-white transition-colors hover:bg-[#2b3949]"
        >
          <AppleIcon className="h-4 w-4" />
          {copy.downloadPrefix} {latest ? versionAnchor(latest) : copy.latestLabel}
        </TrackedLink>
        <a
          href={`${GITHUB_REPO_URL}/releases`}
          target="_blank"
          rel="noreferrer"
          className="inline-flex min-h-[48px] items-center gap-2.5 rounded-full border-2 border-[#151c27] bg-white px-5 py-2.5 text-sm font-semibold text-[#151c27] transition-colors hover:bg-[#f4f8f3]"
        >
          <GitHubIcon className="h-4 w-4" />
          {copy.allReleases}
        </a>
        {meta.length > 0 && (
          <span className="font-mono text-xs uppercase tracking-[0.14em] text-[#575e70] sm:ml-2">
            {meta.join(" · ")}
          </span>
        )}
      </div>
    </section>
  );
}

function ReleaseList({
  releases,
  latestDmg,
  copy,
}: {
  releases: AppReleaseNote[];
  latestDmg: string;
  copy: SiteMessages["releasePage"];
}) {
  if (releases.length === 0) {
    return (
      <section className="mx-auto w-full max-w-[1360px] px-6">
        <div className="flex min-h-[320px] w-full flex-col items-center justify-center gap-4 rounded-[32px] border-2 border-[#151c27] bg-[#f4f8f3] p-10 text-center">
          <h2 className="font-display text-2xl font-semibold tracking-tight text-[#151c27]">
            {copy.unavailableTitle}
          </h2>
          <p className="max-w-md text-[#434d5e]">{copy.unavailableBody}</p>
          <TrackedLink
            href={latestDmg}
            analyticsEventName="download_button_click"
            analyticsLabel="Download latest build"
            analyticsLocation="release_empty_state"
            className="mt-2 inline-flex items-center gap-2 rounded-full bg-[#151c27] px-5 py-2.5 text-sm font-semibold text-white"
          >
            <AppleIcon className="h-4 w-4" />
            {copy.downloadLatest}
          </TrackedLink>
        </div>
      </section>
    );
  }

  return (
    <section className="mx-auto grid max-w-[1360px] gap-10 px-6 lg:grid-cols-[200px_minmax(0,1fr)] lg:gap-16">
      <VersionRail releases={releases} copy={copy} />
      <ol className="relative flex flex-col gap-12">
        <span
          className="pointer-events-none absolute bottom-0 left-[7px] top-3 w-0.5 bg-[#d5dfd0]"
          aria-hidden="true"
        />
        {releases.map((release, index) => (
          <ReleaseEntry
            key={release.tag}
            release={release}
            isLatest={index === 0}
            copy={copy}
          />
        ))}
      </ol>
    </section>
  );
}

function VersionRail({
  releases,
  copy,
}: {
  releases: AppReleaseNote[];
  copy: SiteMessages["releasePage"];
}) {
  return (
    <aside className="hidden lg:block">
      <nav className="sticky top-28" aria-label={copy.versionsLabel}>
        <p className="mb-4 font-mono text-[11px] font-semibold uppercase tracking-[0.18em] text-[#575e70]">
          {copy.versionsLabel}
        </p>
        <ul className="flex flex-col gap-0.5 border-l-2 border-[#d5dfd0]">
          {releases.map((release, index) => (
            <li key={release.tag}>
              <a
                href={`#${versionAnchor(release)}`}
                className="-ml-[2px] flex items-baseline justify-between gap-3 border-l-2 border-transparent py-1.5 pl-4 text-sm text-[#434d5e] transition-colors hover:border-[#32cd32] hover:text-[#151c27]"
              >
                <span className="font-medium">{versionAnchor(release)}</span>
                {index === 0 && (
                  <span className="font-mono text-[10px] font-semibold uppercase tracking-widest text-[#006e0a]">
                    {copy.latestLabel}
                  </span>
                )}
              </a>
            </li>
          ))}
        </ul>
      </nav>
    </aside>
  );
}

function ReleaseEntry({
  release,
  isLatest,
  copy,
}: {
  release: AppReleaseNote;
  isLatest: boolean;
  copy: SiteMessages["releasePage"];
}) {
  const dateLabel = formatPubDate(release.pubDate);
  const sizeLabel = formatSize(release.enclosureSize);
  const tag = versionAnchor(release);

  return (
    <li id={tag} className="relative scroll-mt-28 pl-8 md:pl-10">
      <span
        className={`absolute left-0 top-2.5 h-[16px] w-[16px] rounded-full border-2 border-[#151c27] ${
          isLatest ? "bg-[#b4f36b]" : "bg-white"
        }`}
        aria-hidden="true"
      />

      <div className="flex flex-col gap-4 sm:flex-row sm:items-end sm:justify-between">
        <div>
          <div className="flex flex-wrap items-center gap-2.5">
            <h2 className="font-display text-3xl font-semibold tracking-[-0.03em] text-[#151c27] md:text-4xl">
              <a href={`#${tag}`} className="hover:text-[#006e0a]">
                {release.shortVersionString}
              </a>
            </h2>
            {isLatest && <Badge tone="primary">{copy.latestLabel}</Badge>}
            {release.isPrerelease && (
              <Badge tone="outline">{copy.prereleaseBadge}</Badge>
            )}
            {release.version && (
              <Badge tone="muted">
                {copy.buildPrefix} {release.version}
              </Badge>
            )}
          </div>
          <div className="mt-2 flex flex-wrap items-center gap-x-3 gap-y-1 text-sm text-[#575e70]">
            {[
              dateLabel,
              release.minimumSystemVersion &&
                `macOS ${release.minimumSystemVersion}+`,
              sizeLabel,
            ]
              .filter(Boolean)
              .map((item, i) => (
                <span key={i} className="flex items-center gap-3">
                  {i > 0 && (
                    <span
                      className="h-1 w-1 rounded-full bg-[#bccbb4]"
                      aria-hidden="true"
                    />
                  )}
                  {item}
                </span>
              ))}
          </div>
        </div>

        <div className="flex flex-wrap gap-2">
          {release.enclosureUrl && (
            <TrackedLink
              href={release.enclosureUrl}
              analyticsEventName="download_button_click"
              analyticsLabel={`Download ${tag}`}
              analyticsLocation="release_card"
              className="inline-flex items-center gap-2 rounded-full bg-[#151c27] px-4 py-2 text-sm font-semibold text-white transition-colors hover:bg-[#2b3949]"
            >
              <AppleIcon className="h-3.5 w-3.5" />
              {copy.download}
            </TrackedLink>
          )}
          {release.link && (
            <a
              href={release.link}
              target="_blank"
              rel="noreferrer"
              className="group inline-flex items-center gap-2 rounded-full border-2 border-[#151c27] bg-white px-4 py-2 text-sm font-semibold text-[#151c27] transition-colors hover:bg-[#f4f8f3]"
            >
              {copy.viewOnGithub}
              <ArrowRightIcon className="h-3.5 w-3.5 transition-transform group-hover:translate-x-0.5" />
            </a>
          )}
        </div>
      </div>

      <div className="mt-5 rounded-[28px] border-2 border-[#151c27] bg-[#f9f9ff] p-6 md:p-8">
        {release.releaseNotesMarkdown ? (
          <div className="release-notes max-w-none">
            <ReactMarkdown
              components={{
                a: ({ href, children }) => (
                  <a href={href} target="_blank" rel="noreferrer">
                    {children}
                  </a>
                ),
              }}
            >
              {stripVersionHeading(
                release.releaseNotesMarkdown,
                release.shortVersionString
              )}
            </ReactMarkdown>
          </div>
        ) : (
          <p className="text-[#575e70]">{copy.noNotes}</p>
        )}
      </div>
    </li>
  );
}

function Badge({
  tone,
  children,
}: {
  tone: "primary" | "outline" | "muted";
  children: React.ReactNode;
}) {
  const tones = {
    primary: "border border-[#151c27] bg-[#b4f36b] text-[#151c27]",
    outline: "border border-[#194aff] text-[#194aff]",
    muted: "border border-[#bccbb4] text-[#575e70]",
  };
  return (
    <span
      className={`rounded-full px-2.5 py-0.5 font-mono text-[10px] font-semibold uppercase tracking-widest ${tones[tone]}`}
    >
      {children}
    </span>
  );
}
