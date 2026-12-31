"use client";

import { useState } from "react";
import type { SiteMessages } from "../lib/i18n/messages";
import styles from "./landing.module.css";
import {
  ArrowRightIcon,
  CheckIcon,
  GITHUB_REPO_URL,
  LaptopIcon,
  LockIcon,
  PhoneIcon,
  ServerIcon,
} from "./ui";

export function RemoteLinuxRuntime({
  messages,
}: {
  messages: SiteMessages["remoteLinux"];
}) {
  const [chapter, setChapter] = useState(0);

  return (
    <section
      id="remote-linux"
      className={`${styles.sheet} ${styles.runtime}`}
      aria-labelledby="remote-linux-title"
    >
      <div className={styles.held}>
        <div className={`${styles.container} ${styles.runtimeGrid}`}>
          <div>
            <span className="inline-flex items-center gap-2 rounded-full border border-white/25 bg-white/12 px-3.5 py-1 font-mono text-xs font-semibold uppercase tracking-[0.14em] text-[#b4f36b]">
              <span className="h-2 w-2 rounded-full bg-[#b4f36b]" />
              {messages.badge}
            </span>

            <h2 id="remote-linux-title" className={`${styles.display} mt-4`}>
              {messages.title}
            </h2>

            <p className={styles.lead}>{messages.lead}</p>

            <ol>
              {messages.chapters.map((item, i) => {
                const active = i === chapter;
                return (
                  <li key={item.id} data-active={active}>
                    <button
                      type="button"
                      onClick={() => setChapter(i)}
                      aria-current={active ? "step" : undefined}
                    >
                      <span className={styles.bar}>
                        <span
                          style={{
                            transform: `scaleX(${active ? 1 : i < chapter ? 1 : 0})`,
                          }}
                        />
                      </span>
                      <span className={styles.chapterName}>{item.title}</span>
                    </button>
                    <div className={styles.chapterBody}>
                      <div>
                        <p>{item.body}</p>
                        {i === messages.chapters.length - 1 && (
                          <a
                            href={`${GITHUB_REPO_URL}/blob/main/Runtime/README.md`}
                            target="_blank"
                            rel="noreferrer"
                            className="mt-1 mb-2 inline-flex items-center gap-2 rounded-full bg-[#b4f36b] px-4 py-2 text-sm font-semibold text-[#151c27] transition-colors hover:bg-[#d2ff9e]"
                          >
                            {messages.guideCta}
                            <ArrowRightIcon className="h-4 w-4" />
                          </a>
                        )}
                      </div>
                    </div>
                  </li>
                );
              })}
            </ol>
          </div>

          <div className={styles.runtimeStage}>
            <RuntimeVisual chapter={chapter} visuals={messages.visuals} />
          </div>
        </div>
      </div>
    </section>
  );
}

function RuntimeVisual({
  chapter,
  visuals,
}: {
  chapter: number;
  visuals: SiteMessages["remoteLinux"]["visuals"];
}) {
  if (chapter === 0) {
    return (
      <div className="space-y-4">
        <div className="flex flex-wrap items-center justify-between gap-2 border-b border-[#d5dfd0] pb-3.5">
          <div className="flex items-center gap-2">
            <span className="h-2.5 w-2.5 rounded-full bg-[#32cd32]" />
            <span className="font-mono text-xs font-semibold text-[#151c27]">
              ubuntu-build-01 · arm64 · systemd active
            </span>
          </div>
          <span className="rounded-full border border-[#151c27] bg-[#b4f36b] px-2.5 py-0.5 font-mono text-[11px] font-semibold text-[#151c27]">
            {visuals.headlessBadge}
          </span>
        </div>

        <div className="grid gap-3 sm:grid-cols-3">
          <div className="rounded-2xl border-2 border-dashed border-[#9aa5b5] bg-[#f8fafc] p-3.5">
            <div className="flex items-center justify-between">
              <LaptopIcon className="h-5 w-5 text-[#64748b]" />
              <span className="rounded-full bg-[#e2e8f0] px-2 py-0.5 font-mono text-[10px] font-semibold text-[#475569]">
                {visuals.macStatus}
              </span>
            </div>
            <div className="mt-3 text-sm font-semibold text-[#334155]">MacBook Pro</div>
            <div className="mt-0.5 text-xs text-[#64748b]">{visuals.macSub}</div>
          </div>

          <div className="rounded-2xl border-2 border-[#151c27] bg-[#b4f36b] p-3.5 shadow-sm">
            <div className="flex items-center justify-between">
              <ServerIcon className="h-5 w-5 text-[#151c27]" />
              <span className="rounded-full bg-[#151c27] px-2 py-0.5 font-mono text-[10px] font-semibold text-[#b4f36b]">
                {visuals.linuxStatus}
              </span>
            </div>
            <div className="mt-3 text-sm font-bold text-[#151c27]">
              {visuals.linuxTitle}
            </div>
            <div className="mt-0.5 text-xs font-medium text-[#1e293b]">
              {visuals.linuxSub}
            </div>
          </div>

          <div className="rounded-2xl border-2 border-[#151c27] bg-[#dfe8ff] p-3.5">
            <div className="flex items-center justify-between">
              <PhoneIcon className="h-5 w-5 text-[#194aff]" />
              <span className="inline-flex items-center gap-1 rounded-full bg-white px-2 py-0.5 font-mono text-[10px] font-semibold text-[#151c27]">
                <LockIcon className="h-2.5 w-2.5" />
                E2E
              </span>
            </div>
            <div className="mt-3 text-sm font-semibold text-[#151c27]">iPhone / iPad</div>
            <div className="mt-0.5 text-xs text-[#324351]">{visuals.mobileSub}</div>
          </div>
        </div>

        <div className="rounded-3xl border-2 border-[#151c27] bg-[#151c27] p-4 text-white">
          <div className="flex items-center justify-between gap-2">
            <span className="font-mono text-[11px] uppercase tracking-wider text-[#b4f36b]">
              {visuals.liveSessionLabel}
            </span>
            <span className="rounded-full bg-white/10 px-2.5 py-0.5 font-mono text-[10px] text-white/80">
              Claude Code · Docker
            </span>
          </div>
          <p className="mt-3 text-sm leading-relaxed text-white/90">
            {visuals.liveSessionBody}
          </p>
          <div className="mt-4 flex flex-wrap items-center justify-between gap-2 border-t border-white/10 pt-3">
            <span className="text-xs text-white/70">{visuals.waitingApproval}</span>
            <div className="flex gap-2">
              <span className="rounded-full border border-white/25 px-3 py-1 text-xs font-medium text-white/80">
                {visuals.inspectDiff}
              </span>
              <span className="inline-flex items-center gap-1 rounded-full bg-[#b4f36b] px-3.5 py-1 text-xs font-bold text-[#151c27]">
                <CheckIcon className="h-3.5 w-3.5" />
                {visuals.approvePush}
              </span>
            </div>
          </div>
        </div>
      </div>
    );
  }

  if (chapter === 1) {
    return (
      <div className="space-y-4">
        <div className="flex items-center justify-between border-b border-[#d5dfd0] pb-3">
          <span className="text-sm font-semibold text-[#151c27]">
            {visuals.pairHeader}
          </span>
          <span className="rounded-full border border-[#151c27]/20 bg-[#f4f8f3] px-2.5 py-0.5 font-mono text-[11px] font-semibold text-[#006e0a]">
            Ubuntu 22.04+ · Debian 12+
          </span>
        </div>

        <div className="rounded-2xl border-2 border-[#151c27] bg-[#151c27] p-4 font-mono text-xs leading-6 text-[#e2e8f0]">
          <div className="mb-2 flex items-center gap-1.5">
            <span className="h-2.5 w-2.5 rounded-full bg-[#ff5f57]" />
            <span className="h-2.5 w-2.5 rounded-full bg-[#febc2e]" />
            <span className="h-2.5 w-2.5 rounded-full bg-[#28c840]" />
            <span className="ml-2 text-[11px] text-white/50">ssh dev@ubuntu-build-01</span>
          </div>
          <div>
            <span className="text-[#b4f36b]">$</span> ./rxcode install
          </div>
          <div className="text-white/60">✓ {visuals.pairLine1}</div>
          <div>
            <span className="text-[#b4f36b]">$</span> rxcode start &amp;&amp; rxcode pair
          </div>
          <div className="mt-2 rounded-xl border border-white/15 bg-white/5 p-3">
            <div className="text-[11px] text-[#9cc6ff]">{visuals.pairScan}</div>
            <div className="mt-1 flex items-center justify-between">
              <span className="text-white/75">{visuals.pairCode}</span>
              <span className="rounded-lg bg-[#b4f36b] px-2.5 py-0.5 text-sm font-bold tracking-[0.2em] text-[#151c27]">
                482 917
              </span>
            </div>
          </div>
        </div>

        <div className="grid gap-2.5 sm:grid-cols-2">
          <div className="rounded-2xl border-2 border-[#151c27] bg-[#fff3d1] p-3.5">
            <div className="text-xs font-bold text-[#151c27]">{visuals.sshCardTitle}</div>
            <p className="mt-1 text-xs leading-relaxed text-[#324351]">
              {visuals.sshCardBody}
            </p>
          </div>
          <div className="rounded-2xl border-2 border-[#151c27] bg-[#eaf8dc] p-3.5">
            <div className="text-xs font-bold text-[#151c27]">{visuals.permsCardTitle}</div>
            <p className="mt-1 text-xs leading-relaxed text-[#324351]">
              {visuals.permsCardBody}
            </p>
          </div>
        </div>
      </div>
    );
  }

  if (chapter === 2) {
    return (
      <div className="space-y-4">
        <div className="flex items-center justify-between border-b border-[#d5dfd0] pb-3">
          <span className="text-sm font-semibold text-[#151c27]">
            {visuals.dockerHeader}
          </span>
          <span className="rounded-full border border-[#151c27] bg-[#b4f36b] px-2.5 py-0.5 font-mono text-[11px] font-semibold text-[#151c27]">
            {visuals.dockerBadge}
          </span>
        </div>

        <div className="rounded-2xl border-2 border-[#151c27] bg-[#f4f8f3] p-4">
          <div className="flex flex-wrap items-center justify-between gap-2">
            <span className="font-mono text-xs font-bold text-[#151c27]">
              image: node:22-bookworm
            </span>
            <span className="rounded-full bg-[#151c27] px-2.5 py-0.5 font-mono text-[10px] text-white">
              {visuals.dockerEphemeral}
            </span>
          </div>

          <ul className="mt-3.5 space-y-2 text-xs text-[#151c27]">
            {visuals.dockerRows.map(([label, detail]) => (
              <li
                key={label}
                className="flex items-center justify-between gap-3 rounded-xl border border-[#151c27]/12 bg-white px-3 py-2"
              >
                <span className="font-semibold">{label}</span>
                <span className="text-right text-[#434d5e]">{detail}</span>
              </li>
            ))}
          </ul>
        </div>

        <div className="rounded-2xl border-2 border-[#151c27] bg-[#ffda48] px-4 py-3 text-xs font-medium text-[#151c27]">
          {visuals.dockerGuarantee}
        </div>
      </div>
    );
  }

  return (
    <div className="space-y-4">
      <div className="flex items-center justify-between border-b border-[#d5dfd0] pb-3">
        <span className="text-sm font-semibold text-[#151c27]">
          {visuals.terminalHeader}
        </span>
        <span className="rounded-full border border-[#151c27]/20 bg-[#dfe8ff] px-2.5 py-0.5 font-mono text-[11px] font-semibold text-[#194aff]">
          {visuals.terminalBadge}
        </span>
      </div>

      <div className="grid gap-3 sm:grid-cols-2">
        <div className="rounded-2xl border-2 border-[#151c27] bg-[#151c27] p-4 text-white">
          <div className="font-mono text-[10px] uppercase tracking-wider text-[#b4f36b]">
            {visuals.terminalTitle}
          </div>
          <div className="mt-2 font-mono text-xs text-white/85">
            $ gh auth login --web
            <br />
            <span className="text-[#9cc6ff]">→ OAuth → iPhone</span>
            <br />
            <span className="text-[#b4f36b]">✓ Authenticated</span>
          </div>
          <p className="mt-2.5 text-[11px] text-white/65">{visuals.terminalNote}</p>
        </div>

        <div className="rounded-2xl border-2 border-[#151c27] bg-[#fff3d1] p-4">
          <div className="font-mono text-[10px] uppercase tracking-wider text-[#151c27]">
            {visuals.scheduleTitle}
          </div>
          <ul className="mt-2 space-y-1.5 text-xs font-medium text-[#151c27]">
            {visuals.schedules.map((entry, idx) => (
              <li key={entry} className="flex items-center gap-2">
                <span
                  className="h-2 w-2 rounded-full"
                  style={{
                    background:
                      idx === 0 ? "#32cd32" : idx === 1 ? "#194aff" : "#f97316",
                  }}
                />
                {entry}
              </li>
            ))}
          </ul>
        </div>
      </div>

      <div className="flex items-center justify-between rounded-2xl border-2 border-[#151c27] bg-[#eaf8dc] px-4 py-3 text-xs font-semibold text-[#151c27]">
        <span>{visuals.recoveryNote}</span>
        <span className="ml-3 shrink-0 rounded-full bg-[#151c27] px-2.5 py-0.5 font-mono text-[10px] text-[#b4f36b]">
          {visuals.recoveredBadge}
        </span>
      </div>
    </div>
  );
}
