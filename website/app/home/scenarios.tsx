"use client";

import Image from "next/image";
import { useState } from "react";
import { FlowcyLogo } from "../brand";
import type { SiteMessages } from "../lib/i18n/messages";
import { TrackedLink } from "../tracked-link";
import styles from "./landing.module.css";
import { Scrolled, useScrollProgress } from "./scroll";
import {
  AppleIcon,
  CheckIcon,
  GITHUB_REPO_URL,
  GitHubIcon,
  TestFlightLogo,
} from "./ui";

export type MobileLinks = {
  appStoreUrl?: string;
  testFlightUrl?: string;
  googlePlayUrl?: string;
};

export function WorkflowExamples({
  messages,
}: {
  messages: SiteMessages["scenarios"];
}) {
  const [index, setIndex] = useState(0);
  const [live, setLive] = useState(true);
  const panel = useScrollProgress<HTMLDivElement>("enter", (p) => {
    if (p > 0.35) setLive(true);
  });

  const current = messages.examples[index] ?? messages.examples[0];

  return (
    <section id="scenarios" className={`${styles.sheet} ${styles.teams}`}>
      <div className={`${styles.container} ${styles.held}`}>
        <div className="landing-fade-up">
          <h2 className={styles.display}>{messages.title}</h2>
          <p>{messages.lead}</p>
          <div className="mt-7 flex flex-wrap gap-2">
            {messages.examples.map((item, i) => (
              <button
                type="button"
                key={item.label}
                aria-pressed={index === i}
                onClick={() => {
                  setIndex(i);
                  setLive(true);
                }}
              >
                {item.label}
              </button>
            ))}
          </div>
        </div>

        <div
          ref={panel}
          className={styles.example}
          data-live={live}
          aria-live="polite"
        >
          <div key={index}>
            <p>{current.ask}</p>
            <ul>
              {current.plan.map(([step, agent], i) => (
                <li key={step} style={{ "--i": i } as React.CSSProperties}>
                  <span>
                    <CheckIcon className="h-3.5 w-3.5" />
                  </span>
                  {step}
                  <small>{agent}</small>
                </li>
              ))}
            </ul>
            <div>
              <h3>
                <FlowcyLogo className="h-7 w-7" />
                {current.badge}
              </h3>
              <p>{current.result}</p>
            </div>
          </div>
        </div>
      </div>
    </section>
  );
}

export function Questions({
  messages,
}: {
  messages: SiteMessages["scenarios"];
}) {
  return (
    <section id="questions" className={`${styles.sheet} ${styles.questions}`}>
      <div className={styles.held}>
        <h2 className={`${styles.display} landing-fade-up`}>
          {messages.faqTitle}
        </h2>
        {messages.faqs.map(([question, answer]) => (
          <details key={question}>
            <summary>{question}</summary>
            <p>{answer}</p>
          </details>
        ))}
      </div>
    </section>
  );
}

export function ClosingCTA({
  messages,
  tag,
  dmgUrl,
  links,
}: {
  messages: SiteMessages["scenarios"];
  tag: string;
  dmgUrl: string;
  links: MobileLinks;
}) {
  const hasMobileLinks = Boolean(
    links.appStoreUrl || links.testFlightUrl || links.googlePlayUrl
  );

  return (
    <Scrolled as="section" mode="enter" className={styles.final}>
      <div>
        <span className="mb-5 inline-flex items-center gap-2 rounded-full border border-white/15 bg-white/8 px-3.5 py-1 font-mono text-xs uppercase tracking-[0.14em] text-[#b4f36b]">
          {messages.ctaBadge}
        </span>
        <h2 className={styles.display}>{messages.ctaTitle}</h2>
        <p>{messages.ctaBody}</p>

        <div className="flex flex-wrap items-center justify-center gap-3">
          <TrackedLink
            href={dmgUrl}
            analyticsEventName="download_button_click"
            analyticsLabel={`Download Flowcy Desktop ${tag}`}
            analyticsLocation="closing_cta"
            className={styles.start}
          >
            <AppleIcon className="h-4 w-4" />
            {messages.ctaDownload}
            <span className="text-xs font-normal opacity-75">{tag}</span>
          </TrackedLink>
          <a
            href={GITHUB_REPO_URL}
            target="_blank"
            rel="noreferrer"
            className={styles.finalGhost}
          >
            <GitHubIcon className="h-4 w-4" />
            {messages.ctaGithub}
          </a>
        </div>

        {hasMobileLinks && (
          <div className="mt-7 flex flex-wrap items-center justify-center gap-3">
            {links.appStoreUrl && (
              <TrackedLink
                href={links.appStoreUrl}
                analyticsEventName="app_store_button_click"
                analyticsLabel="Download on the App Store"
                analyticsLocation="closing_cta"
                target="_blank"
                rel="noreferrer"
                className="inline-block transition-opacity hover:opacity-85"
              >
                <Image
                  src="/download-appstore.svg"
                  alt="Download on the App Store"
                  width={160}
                  height={48}
                  unoptimized
                  className="h-[46px] w-auto"
                />
              </TrackedLink>
            )}
            {links.testFlightUrl && (
              <TrackedLink
                href={links.testFlightUrl}
                analyticsEventName="testflight_button_click"
                analyticsLabel="Join iOS beta on TestFlight"
                analyticsLocation="closing_cta"
                target="_blank"
                rel="noreferrer"
                className="inline-flex h-[46px] items-center gap-2.5 rounded-lg border border-white/25 bg-black px-3.5 text-white transition-opacity hover:opacity-85"
              >
                <span className="flex h-7 w-7 items-center justify-center rounded-full bg-[#0a84ff] text-white">
                  <TestFlightLogo className="h-5 w-5" />
                </span>
                <span className="flex flex-col items-start leading-none">
                  <span className="text-[9px] tracking-wide text-white/80">
                    Join beta on
                  </span>
                  <span className="mt-0.5 text-[16px] font-semibold">
                    TestFlight
                  </span>
                </span>
              </TrackedLink>
            )}
            {links.googlePlayUrl && (
              <TrackedLink
                href={links.googlePlayUrl}
                analyticsEventName="google_play_button_click"
                analyticsLabel="Get it on Google Play"
                analyticsLocation="closing_cta"
                target="_blank"
                rel="noreferrer"
                className="inline-block transition-opacity hover:opacity-85"
              >
                <Image
                  src="/download-google-play.svg"
                  alt="Get it on Google Play"
                  width={160}
                  height={48}
                  unoptimized
                  className="h-[46px] w-auto"
                />
              </TrackedLink>
            )}
          </div>
        )}
      </div>
    </Scrolled>
  );
}
