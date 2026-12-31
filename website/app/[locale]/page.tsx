import { notFound } from "next/navigation";
import { CapabilityGallery, WorkflowSteps } from "../home/capabilities";
import { AgentBand, Hero } from "../home/hero";
import styles from "../home/landing.module.css";
import { RemoteLinuxRuntime } from "../home/remote-linux";
import { ClosingCTA, Questions, WorkflowExamples } from "../home/scenarios";
import { Statement, WorkspaceStage } from "../home/workspace-stage";
import { isLocale } from "../lib/i18n/config";
import { getMessages } from "../lib/i18n/messages";
import { formatSize, getLatestRelease } from "../lib/release";
import { SiteFooter } from "../site-footer";
import { SiteNav } from "../site-nav";

export default async function Home({
  params,
}: {
  params: Promise<{ locale: string }>;
}) {
  const { locale } = await params;
  if (!isLocale(locale)) notFound();

  const messages = getMessages(locale);
  const release = await getLatestRelease();
  const sizeLabel = formatSize(release.sizeBytes);
  const mobileLinks = {
    appStoreUrl: process.env.NEXT_PUBLIC_APP_STORE_URL?.trim() || undefined,
    testFlightUrl:
      process.env.NEXT_PUBLIC_IOS_EXTERNAL_TESTFLIGHT_URL?.trim() || undefined,
    googlePlayUrl:
      process.env.NEXT_PUBLIC_GOOGLE_PLAY_EXTERNAL_TEST_URL?.trim() || undefined,
  };

  return (
    <div className={`${styles.page} flex min-h-screen flex-col antialiased`}>
      <SiteNav locale={locale} messages={messages.nav} dmgUrl={release.dmgUrl} />
      <main className="flex-1">
        <Hero
          locale={locale}
          messages={messages.hero}
          tag={release.tag}
          dmgUrl={release.dmgUrl}
          sizeLabel={sizeLabel}
        />
        <AgentBand />
        <WorkspaceStage messages={messages.workspace} />
        <Statement messages={messages.statement} />
        <RemoteLinuxRuntime messages={messages.remoteLinux} />
        <CapabilityGallery messages={messages.capabilities} />
        <WorkflowSteps messages={messages.capabilities} />
        <WorkflowExamples messages={messages.scenarios} />
        <Questions messages={messages.scenarios} />
        <ClosingCTA
          messages={messages.scenarios}
          tag={release.tag}
          dmgUrl={release.dmgUrl}
          links={mobileLinks}
        />
      </main>
      <SiteFooter locale={locale} messages={messages.footer} />
    </div>
  );
}
