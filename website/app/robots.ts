import type { MetadataRoute } from "next";

const SITE_URL = process.env.NEXT_PUBLIC_SITE_URL ?? "https://code.rxlab.app";

export default function robots(): MetadataRoute.Robots {
  return {
    rules: {
      userAgent: "*",
      allow: "/",
      disallow: ["/pair", "/api/"],
    },
    sitemap: `${SITE_URL}/sitemap.xml`,
  };
}
