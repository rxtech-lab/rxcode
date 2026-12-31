"use client";

import type { SiteMessages } from "../lib/i18n/messages";
import styles from "./landing.module.css";
import { Scrolled } from "./scroll";
import {
  ArrowRightIcon,
  CalendarIcon,
  ChatIcon,
  CheckIcon,
  GITHUB_REPO_URL,
  LockIcon,
  PhoneIcon,
  ProductScreenshot,
  SparkIcon,
} from "./ui";

const CARD_VISUALS = [
  <div key="board" className="space-y-2.5">
    <div className="flex items-center justify-between font-mono text-[11px] font-semibold text-[#575e70]">
      <span>IN PROGRESS · 3 AGENTS</span>
      <span className="rounded-full bg-[#b4f36b] px-2 py-0.5 text-[#151c27]">Auto-check</span>
    </div>
    {[
      ["Build activity timeline", "Claude Code", "Passing"],
      ["Fix sync reconnect", "Codex", "Running"],
      ["Add dark mode tokens", "Antigravity", "Pending Review"],
    ].map(([title, agent, status]) => (
      <div
        key={title}
        className="rounded-xl border border-[#151c27]/15 bg-[#f9f9ff] p-2.5"
      >
        <div className="text-xs font-semibold text-[#151c27]">{title}</div>
        <div className="mt-1 flex items-center justify-between font-mono text-[10px] text-[#575e70]">
          <span>{agent}</span>
          <span className="rounded-full bg-[#eaf8dc] px-2 py-0.5 font-semibold text-[#006e0a]">
            {status}
          </span>
        </div>
      </div>
    ))}
  </div>,
  <div key="routing" className="space-y-2.5">
    {[
      ["Architecture & Specs", "Claude Opus", "#ffda48"],
      ["Backend & Tests", "GPT Codex", "#b4f36b"],
      ["Fast UI Polish", "Antigravity", "#dfe8ff"],
      ["Private Offline Checks", "MLX Local", "#ffa48f"],
    ].map(([role, model, bg]) => (
      <div
        key={role}
        className="flex items-center justify-between rounded-xl border border-[#151c27]/15 px-3 py-2.5"
        style={{ background: bg }}
      >
        <span className="text-xs font-semibold text-[#151c27]">{role}</span>
        <span className="rounded-full bg-[#151c27] px-2.5 py-0.5 font-mono text-[10px] font-semibold text-white">
          {model}
        </span>
      </div>
    ))}
  </div>,
  <div key="mobile" className="space-y-2.5">
    <div className="flex items-center gap-2 text-xs font-semibold text-[#151c27]">
      <PhoneIcon className="h-4 w-4 text-[#006e0a]" />
      <span>Flowcy Mobile · Paired</span>
    </div>
    <div className="rounded-2xl border-2 border-[#151c27] bg-[#151c27] p-3 text-white">
      <div className="flex items-center gap-1.5 font-mono text-[10px] text-[#b4f36b]">
        <LockIcon className="h-3 w-3" />
        E2E ENCRYPTED APPROVAL
      </div>
      <p className="mt-1.5 text-xs text-white/90">
        Codex → <span className="font-mono text-[#b4f36b]">swift test</span>
      </p>
      <div className="mt-2.5 grid grid-cols-2 gap-2 text-center text-[11px] font-bold">
        <span className="rounded-lg bg-white/10 py-1 text-white/80">Deny</span>
        <span className="rounded-lg bg-[#b4f36b] py-1 text-[#151c27]">Approve</span>
      </div>
    </div>
  </div>,
  <div key="local" className="space-y-2.5">
    <div className="flex items-center gap-2 text-xs font-semibold text-[#151c27]">
      <SparkIcon className="h-4 w-4 text-[#151c27]" />
      <span>Apple Silicon · Offline</span>
    </div>
    {[
      ["Qwen3-Coder-MLX", "Text · 4-bit", "Ready"],
      ["FLUX.1-dev", "Image Studio", "Installed"],
      ["LTX-Video", "Video Studio", "Installed"],
    ].map(([name, kind, state]) => (
      <div
        key={name}
        className="flex items-center justify-between rounded-xl border border-[#151c27]/15 bg-[#fff7f5] px-3 py-2"
      >
        <div>
          <div className="text-xs font-semibold text-[#151c27]">{name}</div>
          <div className="font-mono text-[10px] text-[#575e70]">{kind}</div>
        </div>
        <span className="rounded-full bg-[#151c27] px-2 py-0.5 font-mono text-[10px] text-[#b4f36b]">
          {state}
        </span>
      </div>
    ))}
  </div>,
  <div key="hooks" className="space-y-2.5">
    <div className="flex items-center gap-2 text-xs font-semibold text-[#151c27]">
      <CalendarIcon className="h-4 w-4 text-[#151c27]" />
      <span>Before Commit Pipeline</span>
    </div>
    {[
      "Flowcy Lint — 0 issues",
      "Unit tests — 42 passed",
      "Branch briefing — published",
    ].map((line) => (
      <div
        key={line}
        className="flex items-center gap-2 rounded-xl border border-[#151c27]/15 bg-[#f8f5ff] px-3 py-2 text-xs font-medium text-[#151c27]"
      >
        <span className="flex h-5 w-5 items-center justify-center rounded-full border border-[#151c27] bg-[#b4f36b]">
          <CheckIcon className="h-3 w-3" />
        </span>
        {line}
      </div>
    ))}
  </div>,
];

const at = (index: number, color?: string) =>
  ({ "--index": index, "--card": color }) as React.CSSProperties;

function showFocused(event: React.FocusEvent<HTMLOListElement>) {
  const section = event.currentTarget.closest("section");
  if (!section) return;
  const distance = section.offsetHeight - window.innerHeight;
  if (
    getComputedStyle(event.currentTarget).display !== "flex" ||
    !(event.target instanceof HTMLElement) ||
    !event.target.matches(":focus-visible")
  ) {
    return;
  }
  const cards = [...event.currentTarget.children];
  const index = cards.findIndex((card) => card.contains(event.target as Node));
  if (index < 0) return;
  const top = section.getBoundingClientRect().top + window.scrollY;
  window.scrollTo({
    top: top + distance * (0.04 + (0.9 * index) / (cards.length - 1)),
    behavior: "instant",
  });
}

export function CapabilityGallery({
  messages,
}: {
  messages: SiteMessages["capabilities"];
}) {
  return (
    <Scrolled
      as="section"
      id="capabilities"
      mode="pin"
      className={`${styles.scene} ${styles.sheet} ${styles.gallery}`}
    >
      <div className={`${styles.stage} ${styles.held}`}>
        <div className={`${styles.container} ${styles.galleryIntro}`}>
          <h2 className={styles.display}>{messages.title}</h2>
          <p>{messages.lead}</p>
        </div>

        <ol onFocus={showFocused}>
          {messages.cards.map((card, i) => (
            <li key={card.name} style={at(i, card.color)}>
              <div>
                <h3>{card.name}</h3>
                <p className={styles.task}>{card.task}</p>
                <p>{card.body}</p>
              </div>
              <div className={styles.galleryVisual}>{CARD_VISUALS[i]}</div>
            </li>
          ))}

          <li style={at(messages.cards.length)} className={styles.darkCard}>
            <div>
              <h3>{messages.openCard.name}</h3>
              <p className={styles.task}>{messages.openCard.task}</p>
              <p>{messages.openCard.body}</p>
              <a href={GITHUB_REPO_URL} target="_blank" rel="noreferrer">
                {messages.openCard.cta}
                <ArrowRightIcon className="h-4 w-4" />
              </a>
            </div>
            <div className={styles.galleryVisual}>
              <div className="space-y-2.5">
                <div className="flex items-center gap-2 font-mono text-xs text-[#b4f36b]">
                  <ChatIcon className="h-4 w-4" />
                  <span>{messages.openCard.toolsLabel}</span>
                </div>
                {messages.openCard.tools.map((tool) => (
                  <div
                    key={tool}
                    className="rounded-xl border border-white/15 bg-white/5 px-3 py-2 text-xs font-medium text-white"
                  >
                    {tool}
                  </div>
                ))}
              </div>
            </div>
          </li>
        </ol>

        <div className={styles.meter} aria-hidden="true" />
      </div>
    </Scrolled>
  );
}

/** Three bold sticky stacking cards, matching github-pm's AgentSteps component. */
export function WorkflowSteps({
  messages,
}: {
  messages: SiteMessages["capabilities"];
}) {
  return (
    <section id="workflow" className={`${styles.sheet} ${styles.steps}`}>
      <div className={`${styles.container} ${styles.held}`}>
        <h2 className={`${styles.display} landing-fade-up`}>
          {messages.stepsTitle}
        </h2>
        <Scrolled as="ol" mode="pin">
          {messages.steps.map((step, i) => (
            <li
              key={step.title}
              style={{ "--index": i, "--card": step.color } as React.CSSProperties}
            >
              <div>
                <h3>{step.title}</h3>
                <p>{step.body}</p>
              </div>
              <div className={styles.stepPicture}>
                <div className="w-full overflow-hidden rounded-2xl border-2 border-[#151c27]">
                  <ProductScreenshot
                    src={`/screenshot/demo/${step.file}.webp`}
                    alt={step.alt}
                  />
                </div>
              </div>
            </li>
          ))}
        </Scrolled>
      </div>
    </section>
  );
}
