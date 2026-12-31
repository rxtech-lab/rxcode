"use client";

import Link from "next/link";
import { usePathname } from "next/navigation";
import { useEffect, useMemo, useRef, useState } from "react";
import { Brand } from "./brand";
import styles from "./home/landing.module.css";
import { AppleIcon, ArrowRightIcon, GITHUB_REPO_URL, GitHubIcon } from "./home/ui";
import { LanguagePicker } from "./language-picker";
import type { Locale } from "./lib/i18n/config";
import type { SiteMessages } from "./lib/i18n/messages";
import { TrackedLink } from "./tracked-link";

const TOP = 80;
const BACK = 48;

export function SiteNav({
  locale,
  messages,
  dmgUrl,
}: {
  locale: Locale;
  messages: SiteMessages["nav"];
  dmgUrl?: string;
}) {
  const pathname = usePathname();
  const homePath = `/${locale}`;
  const isHome = pathname === homePath || pathname === `${homePath}/`;

  const allSections = useMemo(
    () => [
      { id: "workspace", label: messages.workspace },
      { id: "why", label: messages.why },
      { id: "remote-linux", label: messages.remoteLinux },
      { id: "capabilities", label: messages.capabilities },
      { id: "workflow", label: messages.workflow },
      { id: "scenarios", label: messages.scenarios },
      { id: "questions", label: messages.faq },
    ],
    [messages]
  );

  const headerSections = useMemo(
    () => [
      { id: "workspace", label: messages.workspace },
      { id: "remote-linux", label: messages.remoteLinux },
      { id: "capabilities", label: messages.capabilities },
      { id: "scenarios", label: messages.scenarios },
      { id: "questions", label: messages.faq },
    ],
    [messages]
  );

  const compact = useCompactHeader(isHome);
  const activeSection = useActiveSection(isHome, allSections);
  const [menuOpen, setMenuOpen] = useState(false);

  const sectionHref = (id: string) => (isHome ? `#${id}` : `${homePath}#${id}`);
  const releaseHref = `${homePath}/release`;

  return (
    <>
      <nav
        className={styles.header}
        data-compact={isHome && compact}
        aria-label="Primary navigation"
      >
        <div className={styles.headerInner}>
          <Link
            href={homePath}
            aria-label={messages.homeAria}
            className="flex shrink-0 items-center"
          >
            <Brand foldWordmark={isHome} />
          </Link>

          <div className="hidden items-center gap-3.5 lg:flex xl:gap-6">
            {headerSections.map((section) => {
              const active = isHome && activeSection === section.id;
              return (
                <a
                  key={section.id}
                  href={sectionHref(section.id)}
                  className={
                    active
                      ? "whitespace-nowrap border-b-2 border-[#32cd32] pb-1 text-[13px] font-semibold text-[#151c27] transition-colors xl:text-sm"
                      : "whitespace-nowrap border-b-2 border-transparent pb-1 text-[13px] font-medium text-[#283741] transition-colors hover:text-[#151c27] xl:text-sm"
                  }
                >
                  {section.label}
                </a>
              );
            })}
            <Link
              href={releaseHref}
              data-fold=""
              className={
                pathname?.startsWith(releaseHref)
                  ? "whitespace-nowrap border-b-2 border-[#32cd32] pb-1 text-[13px] font-semibold text-[#151c27] transition-colors xl:text-sm"
                  : "whitespace-nowrap border-b-2 border-transparent pb-1 text-[13px] font-medium text-[#575e70] transition-colors hover:text-[#151c27] xl:text-sm"
              }
            >
              {messages.releases}
            </Link>
          </div>

          <div className="flex items-center gap-2">
            <div data-fold="">
              <LanguagePicker locale={locale} label={messages.languageLabel} />
            </div>
            <a
              href={GITHUB_REPO_URL}
              target="_blank"
              rel="noreferrer"
              data-fold=""
              aria-label={messages.githubAria}
              className="hidden h-9 w-9 items-center justify-center rounded-full text-[#151c27] transition-colors hover:bg-[#151c27]/8 sm:inline-flex"
            >
              <GitHubIcon className="h-[18px] w-[18px]" />
            </a>
            <DownloadButton
              dmgUrl={dmgUrl}
              releaseHref={releaseHref}
              label={messages.download}
              location="top_nav"
            />
            <button
              type="button"
              onClick={() => setMenuOpen(true)}
              aria-label={messages.openMenu}
              aria-expanded={menuOpen}
              className="inline-flex h-9 w-9 items-center justify-center rounded-full text-[#151c27] transition-colors hover:bg-[#151c27]/8 lg:hidden"
            >
              <MenuIcon className="h-5 w-5" />
            </button>
          </div>
        </div>
      </nav>

      {isHome && <SectionRail active={activeSection} sections={allSections} />}

      <MobileMenu
        open={menuOpen}
        onClose={() => setMenuOpen(false)}
        locale={locale}
        homePath={homePath}
        releaseHref={releaseHref}
        dmgUrl={dmgUrl}
        messages={messages}
        items={[
          ...allSections.map((s) => ({
            href: sectionHref(s.id),
            label: s.label,
            active: isHome && activeSection === s.id,
          })),
          {
            href: releaseHref,
            label: messages.releases,
            active: Boolean(pathname?.startsWith(releaseHref)),
          },
        ]}
      />
    </>
  );
}

function SectionRail({
  active,
  sections,
}: {
  active: string | null;
  sections: readonly { id: string; label: string }[];
}) {
  return (
    <ul
      className={styles.rail}
      data-shown={active !== null}
      aria-label="Page sections"
    >
      {sections.map(({ id, label }) => (
        <li key={id}>
          <a
            href={`#${id}`}
            aria-current={active === id ? "location" : undefined}
          >
            <span>{label}</span>
          </a>
        </li>
      ))}
    </ul>
  );
}

function DownloadButton({
  dmgUrl,
  releaseHref,
  label,
  location,
  className = "",
}: {
  dmgUrl?: string;
  releaseHref: string;
  label: string;
  location: string;
  className?: string;
}) {
  const classes = `${styles.navCta} ${className}`;

  if (!dmgUrl) {
    return (
      <Link href={releaseHref} className={classes}>
        <AppleIcon className="h-3.5 w-3.5" />
        {label}
      </Link>
    );
  }

  return (
    <TrackedLink
      href={dmgUrl}
      analyticsEventName="download_button_click"
      analyticsLabel="Download Flowcy Desktop for macOS"
      analyticsLocation={location}
      className={classes}
    >
      <AppleIcon className="h-3.5 w-3.5" />
      {label}
    </TrackedLink>
  );
}

function MobileMenu({
  open,
  onClose,
  locale,
  homePath,
  releaseHref,
  dmgUrl,
  messages,
  items,
}: {
  open: boolean;
  onClose: () => void;
  locale: Locale;
  homePath: string;
  releaseHref: string;
  dmgUrl?: string;
  messages: SiteMessages["nav"];
  items: { href: string; label: string; active: boolean }[];
}) {
  const dialogRef = useRef<HTMLDialogElement>(null);

  useEffect(() => {
    const dialog = dialogRef.current;
    if (!dialog) return;
    if (open && !dialog.open) dialog.showModal();
    if (!open && dialog.open) dialog.close();
  }, [open]);

  return (
    <dialog
      ref={dialogRef}
      onClose={onClose}
      onClick={(event) => {
        if (event.target === event.currentTarget) onClose();
      }}
      className="fixed inset-0 m-0 h-full max-h-none w-full max-w-none bg-transparent p-3 backdrop:bg-[#151c27]/45 backdrop:backdrop-blur-sm lg:hidden"
    >
      <div className="flex flex-col rounded-[28px] border-2 border-[#151c27] bg-white p-4 shadow-2xl">
        <div className="flex h-12 items-center justify-between pl-1">
          <Link href={homePath} onClick={onClose}>
            <Brand />
          </Link>
          <div className="flex items-center gap-2">
            <LanguagePicker locale={locale} label={messages.languageLabel} />
            <button
              type="button"
              onClick={onClose}
              aria-label={messages.closeMenu}
              className="inline-flex h-10 w-10 items-center justify-center rounded-full text-[#151c27] transition-colors hover:bg-[#151c27]/8"
            >
              <CloseIcon className="h-5 w-5" />
            </button>
          </div>
        </div>
        <ul className="mt-2 flex flex-col gap-1">
          {items.map((item) => (
            <li key={item.href}>
              <Link
                href={item.href}
                onClick={onClose}
                aria-current={item.active ? "page" : undefined}
                className={`flex items-center justify-between rounded-2xl px-4 py-3 text-base font-medium transition-colors ${
                  item.active
                    ? "bg-[#b4f36b] text-[#151c27]"
                    : "text-[#434d5e] hover:bg-[#f4f8f3] hover:text-[#151c27]"
                }`}
              >
                {item.label}
                <ArrowRightIcon className="h-4 w-4 opacity-60" />
              </Link>
            </li>
          ))}
        </ul>
        <div className="mt-4 flex gap-2 border-t border-[#d5dfd0] pt-4">
          <a
            href={GITHUB_REPO_URL}
            target="_blank"
            rel="noreferrer"
            className="inline-flex flex-1 items-center justify-center gap-2 rounded-full border-2 border-[#151c27] bg-white px-4 py-2.5 text-sm font-semibold text-[#151c27]"
          >
            <GitHubIcon className="h-4 w-4" />
            GitHub
          </a>
          <DownloadButton
            dmgUrl={dmgUrl}
            releaseHref={releaseHref}
            label={messages.download}
            location="mobile_menu"
            className="flex-1 py-2.5"
          />
        </div>
      </div>
    </dialog>
  );
}

function useCompactHeader(enabled: boolean) {
  const [compact, setCompact] = useState(false);

  useEffect(() => {
    if (!enabled) return;
    let lowest = 0;
    function update() {
      const y = Math.max(0, window.scrollY);
      if (y <= TOP || y < lowest - BACK) {
        setCompact(false);
        lowest = y;
      } else if (y > lowest) {
        setCompact(true);
        lowest = y;
      }
    }
    update();
    window.addEventListener("scroll", update, { passive: true });
    return () => window.removeEventListener("scroll", update);
  }, [enabled]);

  return enabled && compact;
}

function useActiveSection(
  enabled: boolean,
  sections: readonly { id: string }[]
) {
  const [activeId, setActiveId] = useState<string | null>(null);

  useEffect(() => {
    if (!enabled) return;
    const elements = sections
      .map((s) => document.getElementById(s.id))
      .filter((el): el is HTMLElement => el !== null);
    if (elements.length === 0) return;

    const observer = new IntersectionObserver(
      (entries) => {
        for (const { isIntersecting, target } of entries) {
          setActiveId((id) =>
            isIntersecting ? target.id : id === target.id ? null : id
          );
        }
      },
      { rootMargin: "-45% 0px -45% 0px" }
    );

    elements.forEach((el) => observer.observe(el));
    return () => observer.disconnect();
  }, [enabled, sections]);

  return enabled ? activeId : null;
}

type IconProps = { className?: string };

function MenuIcon({ className = "" }: IconProps) {
  return (
    <svg viewBox="0 0 24 24" className={className} fill="none" stroke="currentColor" strokeWidth="1.9" strokeLinecap="round" aria-hidden="true">
      <path d="M4 8h16M4 16h16" />
    </svg>
  );
}

function CloseIcon({ className = "" }: IconProps) {
  return (
    <svg viewBox="0 0 24 24" className={className} fill="none" stroke="currentColor" strokeWidth="1.9" strokeLinecap="round" aria-hidden="true">
      <path d="M6 6l12 12M18 6 6 18" />
    </svg>
  );
}
