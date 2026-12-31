import type { MetadataRoute } from "next";
import { locales } from "./lib/i18n/config";

const SITE_URL = process.env.NEXT_PUBLIC_SITE_URL ?? "https://code.rxlab.app";
const PAGES = ["", "/release", "/privacy", "/user-agreement"] as const;

export default function sitemap(): MetadataRoute.Sitemap {
  const entries: MetadataRoute.Sitemap = [];

  for (const subpath of PAGES) {
    const languages = {
      en: `${SITE_URL}/en${subpath}`,
      "zh-CN": `${SITE_URL}/zh-CN${subpath}`,
      "zh-HK": `${SITE_URL}/zh-HK${subpath}`,
      ja: `${SITE_URL}/jp${subpath}`,
    };

    for (const locale of locales) {
      entries.push({
        url: `${SITE_URL}/${locale}${subpath}`,
        lastModified: new Date(),
        changeFrequency: subpath === "" ? "weekly" : "monthly",
        priority: subpath === "" ? 1 : 0.7,
        alternates: { languages },
      });
    }
  }

  return entries;
}
