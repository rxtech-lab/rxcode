export const locales = ["en", "zh-CN", "zh-HK", "jp"] as const;
export type Locale = (typeof locales)[number];
export const defaultLocale: Locale = "en";

export const localeNames: Record<Locale, string> = {
  en: "English",
  "zh-CN": "简体中文",
  "zh-HK": "繁體中文",
  jp: "日本語",
};

export const localeShortLabels: Record<Locale, string> = {
  en: "EN",
  "zh-CN": "简",
  "zh-HK": "繁",
  jp: "JP",
};

/** BCP-47 lang attribute / hreflang code for SEO and typography. */
export const localeHtmlLang: Record<Locale, string> = {
  en: "en",
  "zh-CN": "zh-CN",
  "zh-HK": "zh-HK",
  jp: "ja",
};

export const localeOgCode: Record<Locale, string> = {
  en: "en_US",
  "zh-CN": "zh_CN",
  "zh-HK": "zh_HK",
  jp: "ja_JP",
};

export function isLocale(value: string | undefined): value is Locale {
  return !!value && (locales as readonly string[]).includes(value);
}

/** Build canonical + hreflang alternate links for a localized subpath ("" or "/release"). */
export function buildLocaleAlternates(locale: Locale, subpath = "") {
  const normalized = subpath ? (subpath.startsWith("/") ? subpath : `/${subpath}`) : "";
  return {
    canonical: `/${locale}${normalized}`,
    languages: {
      en: `/en${normalized}`,
      "zh-CN": `/zh-CN${normalized}`,
      "zh-HK": `/zh-HK${normalized}`,
      ja: `/jp${normalized}`,
      "x-default": `/en${normalized}`,
    },
  };
}
