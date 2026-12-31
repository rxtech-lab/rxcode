import { NextRequest, NextResponse } from "next/server";
import { defaultLocale, locales, type Locale } from "./app/lib/i18n/config";

function detectLocale(req: NextRequest): Locale {
  const cookieLocale = req.cookies.get("NEXT_LOCALE")?.value;
  if (cookieLocale && (locales as readonly string[]).includes(cookieLocale)) {
    return cookieLocale as Locale;
  }

  const accept = (req.headers.get("accept-language") ?? "").toLowerCase();
  if (accept.includes("zh-hk") || accept.includes("zh-hant") || accept.includes("zh-tw")) {
    return "zh-HK";
  }
  if (accept.includes("zh")) {
    return "zh-CN";
  }
  if (accept.includes("ja")) {
    return "jp";
  }
  return defaultLocale;
}

export function proxy(req: NextRequest) {
  const { pathname } = req.nextUrl;

  // Keep technical, metadata, API, and mobile pairing routes unprefixed.
  if (
    pathname.startsWith("/api/") ||
    pathname.startsWith("/.well-known/") ||
    pathname.startsWith("/pair") ||
    pathname === "/opengraph-image" ||
    pathname === "/robots.txt" ||
    pathname === "/sitemap.xml"
  ) {
    return NextResponse.next();
  }

  // Redirect /ja or /ja/* to canonical /jp pathname.
  if (pathname === "/ja" || pathname.startsWith("/ja/")) {
    const url = req.nextUrl.clone();
    url.pathname = pathname.replace(/^\/ja(?=\/|$)/, "/jp");
    return NextResponse.redirect(url, 308);
  }

  const hasLocalePrefix = locales.some(
    (l) => pathname === `/${l}` || pathname.startsWith(`/${l}/`)
  );
  if (hasLocalePrefix) {
    return NextResponse.next();
  }

  const detected = detectLocale(req);
  const url = req.nextUrl.clone();
  url.pathname = `/${detected}${pathname === "/" ? "" : pathname}`;
  return NextResponse.redirect(url);
}

export const config = {
  matcher: [
    "/((?!_next/static|_next/image|favicon.ico|icon.svg|apple-icon.png|.*\\..*).*)",
  ],
};
