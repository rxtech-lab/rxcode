import type { ReactNode } from "react";
import type { Locale } from "./lib/i18n/config";
import type { SiteMessages } from "./lib/i18n/messages";
import { SiteFooter } from "./site-footer";
import { SiteNav } from "./site-nav";

type LegalPageProps = {
  locale: Locale;
  messages: SiteMessages;
  eyebrow: string;
  title: string;
  description: string;
  children: ReactNode;
};

export function LegalPage({
  locale,
  messages,
  eyebrow,
  title,
  description,
  children,
}: LegalPageProps) {
  return (
    <div className="flex min-h-screen flex-col bg-white text-[#151c27]">
      <SiteNav locale={locale} messages={messages.nav} />
      <main className="flex-1 pb-24">
        <section className="mx-auto max-w-[1000px] px-6 pt-32 pb-10 md:pt-40">
          <span className="inline-flex items-center gap-2 rounded-full border-2 border-[#151c27] bg-[#b4f36b] px-3.5 py-1 font-mono text-xs font-semibold uppercase tracking-[0.14em] text-[#151c27]">
            {eyebrow}
          </span>
          <h1 className="mt-5 font-display text-5xl font-semibold leading-[1.02] tracking-[-0.05em] text-[#151c27] md:text-7xl">
            {title}
          </h1>
          <p className="mt-5 max-w-2xl text-lg leading-relaxed text-[#434d5e]">
            {description}
          </p>
        </section>
        <section className="mx-auto max-w-[1000px] px-6">
          <article className="legal-content rounded-[32px] border-2 border-[#151c27] bg-[#f9f9ff] p-7 md:p-10">
            {children}
          </article>
        </section>
      </main>
      <SiteFooter locale={locale} messages={messages.footer} />
    </div>
  );
}
