import type { Metadata } from "next";
import { notFound } from "next/navigation";
import UserAgreementContent from "@/content/user-agreement.mdx";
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
    title: messages.meta.agreementTitle,
    description: messages.meta.agreementDescription,
    alternates: buildLocaleAlternates(locale, "/user-agreement"),
  };
}

export default async function UserAgreementPage({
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
      eyebrow={messages.legalPages.agreementEyebrow}
      title={messages.legalPages.agreementTitle}
      description={messages.meta.agreementDescription}
    >
      <UserAgreementContent />
    </LegalPage>
  );
}
