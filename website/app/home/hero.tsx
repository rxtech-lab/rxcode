"use client";

import Image from "next/image";
import Link from "next/link";
import type { Locale } from "../lib/i18n/config";
import type { SiteMessages } from "../lib/i18n/messages";
import { TrackedLink } from "../tracked-link";
import styles from "./landing.module.css";
import { Scrolled } from "./scroll";
import {
  AGENTS,
  AppleIcon,
  ArrowRightIcon,
  LaptopIcon,
  PhoneIcon,
  ProductScreenshot,
  ServerIcon,
} from "./ui";

export function Hero({
  locale,
  messages,
  tag,
  dmgUrl,
  sizeLabel,
}: {
  locale: Locale;
  messages: SiteMessages["hero"];
  tag: string;
  dmgUrl: string;
  sizeLabel: string | null;
}) {
  return (
    <Scrolled
      as="section"
      mode="leave"
      className={styles.hero}
      aria-labelledby="flowcy-title"
    >
      <div className={styles.container}>
        <div className={styles.intro}>
          <Link
            href={`/${locale}/release`}
            className="mb-5 inline-flex items-center gap-2 rounded-full border border-[#151c27]/15 bg-[#f4f8f3] px-3.5 py-1.5 text-xs font-semibold text-[#151c27] transition-colors hover:border-[#151c27]/40"
          >
            <span className="h-2 w-2 rounded-full bg-[#32cd32]" />
            <span>
              {tag} {messages.releaseSuffix}
            </span>
            <span className="text-[#575e70]">· {messages.platforms}</span>
            <ArrowRightIcon className="h-3.5 w-3.5" />
          </Link>

          <h1 id="flowcy-title">
            <span className="block">{messages.brandLine}</span>
            {messages.titleLine2}{" "}
            <span className={styles.underline}>
              {messages.titleUnderline}
              <svg viewBox="0 0 360 18" preserveAspectRatio="none" aria-hidden="true">
                <path
                  d="M4 15Q128 -2 356 7Q218 6 116 16"
                  stroke="#87de33"
                  strokeWidth="5"
                  fill="none"
                  strokeLinecap="round"
                />
              </svg>
            </span>
          </h1>

          <p>{messages.description}</p>

          <div className="flex flex-wrap items-center gap-3">
            <TrackedLink
              href={dmgUrl}
              analyticsEventName="download_button_click"
              analyticsLabel={`Download Flowcy Desktop for macOS ${tag}`}
              analyticsLocation="hero"
              className={styles.start}
            >
              <AppleIcon className="h-4 w-4" />
              {messages.downloadCta}
              <span className="text-xs font-normal opacity-75">{tag}</span>
            </TrackedLink>
            <a href="#remote-linux" className={styles.watch}>
              {messages.remoteCta}
              <ArrowRightIcon className="h-4 w-4" />
            </a>
          </div>
          {sizeLabel && (
            <div className="mt-3 font-mono text-xs text-[#575e70]">
              {messages.dmgMetaPrefix} · {sizeLabel} {messages.dmgMetaSuffix}
            </div>
          )}
        </div>

        <div className={styles.artwork}>
          <div className={styles.heroCard}>
            <div className="mb-3 flex flex-wrap items-center justify-between gap-2 px-1">
              <div className="flex items-center gap-1.5">
                <span className="h-3 w-3 rounded-full border border-[#151c27]/20 bg-[#ff5f57]" />
                <span className="h-3 w-3 rounded-full border border-[#151c27]/20 bg-[#febc2e]" />
                <span className="h-3 w-3 rounded-full border border-[#151c27]/20 bg-[#28c840]" />
                <span className="ml-2 font-mono text-[11px] font-semibold text-[#575e70]">
                  Flowcy Desktop · Orbit Studio
                </span>
              </div>
              <span className="inline-flex items-center gap-1.5 rounded-full border border-[#151c27] bg-[#b4f36b] px-2.5 py-0.5 text-[11px] font-semibold text-[#151c27]">
                <span className="h-1.5 w-1.5 rounded-full bg-[#006e0a]" />
                {messages.agentsActive}
              </span>
            </div>

            <div className="overflow-hidden rounded-[20px] border-2 border-[#151c27] bg-[#07132b]">
              <ProductScreenshot
                src="/screenshot/demo/workspace.webp"
                alt={messages.screenshotAlt}
                priority
              />
            </div>

            <div className="mt-3 grid grid-cols-3 gap-2">
              <div className="flex items-center gap-2 rounded-2xl border border-[#151c27]/15 bg-white px-3 py-2">
                <LaptopIcon className="h-4 w-4 shrink-0 text-[#151c27]" />
                <div className="min-w-0">
                  <div className="truncate text-xs font-semibold text-[#151c27]">
                    {messages.macTitle}
                  </div>
                  <div className="truncate text-[11px] text-[#575e70]">
                    {messages.macSub}
                  </div>
                </div>
              </div>
              <div className="flex items-center gap-2 rounded-2xl border border-[#151c27] bg-[#dfe8ff] px-3 py-2">
                <ServerIcon className="h-4 w-4 shrink-0 text-[#194aff]" />
                <div className="min-w-0">
                  <div className="truncate text-xs font-semibold text-[#151c27]">
                    {messages.linuxTitle}
                  </div>
                  <div className="truncate text-[11px] text-[#324351]">
                    {messages.linuxSub}
                  </div>
                </div>
              </div>
              <div className="flex items-center gap-2 rounded-2xl border border-[#151c27]/15 bg-white px-3 py-2">
                <PhoneIcon className="h-4 w-4 shrink-0 text-[#006e0a]" />
                <div className="min-w-0">
                  <div className="truncate text-xs font-semibold text-[#151c27]">
                    {messages.mobileTitle}
                  </div>
                  <div className="truncate text-[11px] text-[#575e70]">
                    {messages.mobileSub}
                  </div>
                </div>
              </div>
            </div>
          </div>
        </div>
      </div>
    </Scrolled>
  );
}

/** Scrolling lime band of supported coding agents, matching github-pm's ModuleBand. */
export function AgentBand() {
  const items = [...AGENTS, ...AGENTS];

  return (
    <Scrolled mode="cross" className={styles.band}>
      <div aria-hidden="true">
        {items.map((agent, i) => (
          <span key={`${agent.name}-${i}`}>
            <span className={styles.agentBadge}>
              <Image
                src={agent.logo}
                alt=""
                width={32}
                height={32}
                unoptimized
                className="h-full w-full object-contain"
              />
            </span>
            {agent.name}
          </span>
        ))}
      </div>
    </Scrolled>
  );
}
