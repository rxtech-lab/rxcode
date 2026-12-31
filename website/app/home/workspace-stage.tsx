"use client";

import { useState } from "react";
import type { SiteMessages } from "../lib/i18n/messages";
import styles from "./landing.module.css";
import { Scrolled } from "./scroll";
import { ProductScreenshot } from "./ui";

export function WorkspaceStage({
  messages,
}: {
  messages: SiteMessages["workspace"];
}) {
  const [active, setActive] = useState(0);
  const current = messages.views[active] ?? messages.views[0];

  return (
    <Scrolled
      as="section"
      id="workspace"
      mode="pin"
      className={`${styles.scene} ${styles.product}`}
    >
      <div className={`${styles.stage} ${styles.held}`}>
        <div className={styles.container}>
          <h2 className={styles.display}>{messages.title}</h2>
          <p>{current.caption}</p>

          <div
            className="mt-5 flex flex-wrap items-center justify-center gap-2"
            role="tablist"
            aria-label={messages.title}
          >
            {messages.views.map((view, idx) => (
              <button
                key={view.id}
                type="button"
                role="tab"
                aria-selected={active === idx}
                onClick={() => setActive(idx)}
                className={`cursor-pointer rounded-full border-2 px-4 py-1.5 text-sm font-semibold transition-colors ${
                  active === idx
                    ? "border-[#151c27] bg-[#151c27] text-white"
                    : "border-[#151c27]/20 bg-white text-[#151c27] hover:border-[#151c27]"
                }`}
              >
                {view.label}
              </button>
            ))}
          </div>
        </div>

        <div className={styles.frame}>
          <div className={styles.windowFrame}>
            <ProductScreenshot
              src={`/screenshot/demo/${current.file}.webp`}
              alt={`${current.label} — Flowcy Desktop`}
            />
          </div>
        </div>
      </div>
    </Scrolled>
  );
}

/** Words for spaced scripts, single characters for Chinese and Japanese. */
function splitWords(text: string) {
  return (
    text.match(
      /[\u3040-\u30ff\u3400-\u9fff][\u3000-\u303f\uff00-\uffef]*|[^\s\u3040-\u30ff\u3400-\u9fff]+\s*|\s+/g
    ) ?? []
  );
}

/** Scroll-lit statement sheet, matching github-pm's Statement component. */
export function Statement({
  messages,
}: {
  messages: SiteMessages["statement"];
}) {
  const words = splitWords(messages.text);

  return (
    <section id="why" className={`${styles.sheet} ${styles.statement}`}>
      <div className={`${styles.container} ${styles.held}`}>
        <Scrolled mode="read">
          <p style={{ "--count": words.length } as React.CSSProperties}>
            <span className="sr-only">{messages.text}</span>
            <span aria-hidden="true">
              {words.map((word, i) => (
                <span key={i} style={{ "--i": i } as React.CSSProperties}>
                  {word}
                </span>
              ))}
            </span>
          </p>
        </Scrolled>
      </div>
    </section>
  );
}
