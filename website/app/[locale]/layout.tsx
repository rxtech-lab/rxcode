import type { Metadata } from "next";
import { Geist, Inter, JetBrains_Mono } from "next/font/google";
import { notFound } from "next/navigation";
import { GoogleAnalytics } from "../analytics";
import "../globals.css";
import {
  buildLocaleAlternates,
  isLocale,
  localeHtmlLang,
  localeOgCode,
  locales,
} from "../lib/i18n/config";
import { getMessages } from "../lib/i18n/messages";
import { PageViewTracker } from "../page-view-tracker";

const inter = Inter({
  variable: "--font-inter",
  subsets: ["latin"],
  display: "swap",
});

const geist = Geist({
  variable: "--font-geist",
  subsets: ["latin"],
  display: "swap",
});

const jetbrainsMono = JetBrains_Mono({
  variable: "--font-jetbrains-mono",
  subsets: ["latin"],
  display: "swap",
});

export function generateStaticParams() {
  return locales.map((locale) => ({ locale }));
}

export async function generateMetadata({
  params,
}: {
  params: Promise<{ locale: string }>;
}): Promise<Metadata> {
  const { locale } = await params;
  if (!isLocale(locale)) return {};
  const messages = getMessages(locale);
  const ogUrl = `/api/og?title=${encodeURIComponent(messages.meta.title)}&description=${encodeURIComponent(messages.meta.ogDescription)}`;

  return {
    metadataBase: new URL(
      process.env.NEXT_PUBLIC_SITE_URL ?? "https://code.rxlab.app"
    ),
    title: messages.meta.title,
    description: messages.meta.description,
    alternates: buildLocaleAlternates(locale),
    openGraph: {
      title: messages.meta.title,
      description: messages.meta.description,
      type: "website",
      url: `/${locale}`,
      siteName: "Flowcy Desktop",
      locale: localeOgCode[locale],
      images: [
        {
          url: ogUrl,
          width: 1200,
          height: 630,
          alt: messages.meta.title,
        },
      ],
    },
    twitter: {
      card: "summary_large_image",
      title: messages.meta.title,
      description: messages.meta.description,
      images: [ogUrl],
    },
  };
}

export default async function LocaleLayout({
  children,
  params,
}: Readonly<{
  children: React.ReactNode;
  params: Promise<{ locale: string }>;
}>) {
  const { locale } = await params;
  if (!isLocale(locale)) notFound();

  return (
    <html
      lang={localeHtmlLang[locale]}
      className={`${inter.variable} ${geist.variable} ${jetbrainsMono.variable}`}
    >
      <body className="flex min-h-screen flex-col bg-white text-[#151c27]">
        {children}
        <PageViewTracker />
      </body>
      <GoogleAnalytics />
    </html>
  );
}
