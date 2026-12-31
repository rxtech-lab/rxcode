import type { Metadata } from "next";
import { notFound } from "next/navigation";
import PrivacyContent from "@/content/privacy.mdx";
import { LegalPage } from "../../legal-page";
import { buildLocaleAlternates, isLocale } from "../../lib/i18n/config";
import { getMessages } from "../../lib/i18n/messages";

export async function generateMetadata({
  params,
}: {
  params: Promise<{ locale: string }>;
}): Promise<Metadata> {
  const { locale } = await params;
  if (!isLocale(locale)) return {};
  const messages = getMessages(locale);

  return {
    title: messages.meta.privacyTitle,
    description: messages.meta.privacyDescription,
    alternates: buildLocaleAlternates(locale, "/privacy"),
  };
}

export default async function PrivacyPage({
  params,
}: {
  params: Promise<{ locale: string }>;
}) {
  const { locale } = await params;
  if (!isLocale(locale)) notFound();
  const messages = getMessages(locale);

  return (
    <LegalPage
      locale={locale}
      messages={messages}
      eyebrow={messages.legalPages.privacyEyebrow}
      title={messages.legalPages.privacyTitle}
      description={messages.meta.privacyDescription}
    >
      <PrivacyContent />
    </LegalPage>
  );
}
