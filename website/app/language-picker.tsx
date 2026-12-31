"use client";

import { useEffect, useRef, useState } from "react";
import { usePathname, useRouter } from "next/navigation";
import {
  locales,
  localeNames,
  localeShortLabels,
  type Locale,
} from "./lib/i18n/config";

function persistLocaleCookie(next: Locale) {
  if (typeof document === "undefined") return;
  document.cookie = `NEXT_LOCALE=${next}; path=/; max-age=31536000; samesite=lax`;
}

export function LanguagePicker({
  locale,
  label = "Language",
}: {
  locale: Locale;
  label?: string;
}) {
  const [open, setOpen] = useState(false);
  const containerRef = useRef<HTMLDivElement>(null);
  const pathname = usePathname() ?? `/${locale}`;
  const router = useRouter();

  useEffect(() => {
    if (!open) return;
    function onPointerDown(event: MouseEvent) {
      if (!containerRef.current?.contains(event.target as Node)) {
        setOpen(false);
      }
    }
    function onKeyDown(event: KeyboardEvent) {
      if (event.key === "Escape") setOpen(false);
    }
    document.addEventListener("mousedown", onPointerDown);
    document.addEventListener("keydown", onKeyDown);
    return () => {
      document.removeEventListener("mousedown", onPointerDown);
      document.removeEventListener("keydown", onKeyDown);
    };
  }, [open]);

  function switchLocale(next: Locale) {
    setOpen(false);
    if (next === locale) return;
    persistLocaleCookie(next);
    const rest = pathname.replace(/^\/(?:en|zh-CN|zh-HK|jp)(?=\/|$)/, "");
    const hash = typeof window !== "undefined" ? window.location.hash : "";
    const search = typeof window !== "undefined" ? window.location.search : "";
    router.push(`/${next}${rest}${search}${hash}`);
  }

  return (
    <div ref={containerRef} className="relative">
      <button
        type="button"
        onClick={() => setOpen((prev) => !prev)}
        aria-label={label}
        aria-haspopup="listbox"
        aria-expanded={open}
        className="inline-flex h-9 cursor-pointer items-center gap-1.5 rounded-full border border-[#151c27]/15 bg-white/80 px-3 text-xs font-semibold text-[#151c27] transition-colors hover:border-[#151c27]/45"
      >
        <GlobeIcon className="h-3.5 w-3.5" />
        <span>{localeShortLabels[locale]}</span>
      </button>

      {open && (
        <ul
          role="listbox"
          aria-label={label}
          className="absolute right-0 mt-2 w-40 overflow-hidden rounded-2xl border-2 border-[#151c27] bg-white p-1.5 shadow-xl"
        >
          {locales.map((item) => {
            const selected = item === locale;
            return (
              <li key={item}>
                <button
                  type="button"
                  role="option"
                  aria-selected={selected}
                  onClick={() => switchLocale(item)}
                  className={`flex w-full cursor-pointer items-center justify-between rounded-xl px-3 py-2 text-left text-xs font-semibold transition-colors ${
                    selected
                      ? "bg-[#b4f36b] text-[#151c27]"
                      : "text-[#324351] hover:bg-[#f4f8f3] hover:text-[#151c27]"
                  }`}
                >
                  <span>{localeNames[item]}</span>
                  {selected && (
                    <span className="h-1.5 w-1.5 rounded-full bg-[#151c27]" />
                  )}
                </button>
              </li>
            );
          })}
        </ul>
      )}
    </div>
  );
}

function GlobeIcon({ className = "" }: { className?: string }) {
  return (
    <svg
      viewBox="0 0 24 24"
      className={className}
      fill="none"
      stroke="currentColor"
      strokeWidth="1.9"
      strokeLinecap="round"
      strokeLinejoin="round"
      aria-hidden="true"
    >
      <circle cx="12" cy="12" r="9.5" />
      <path d="M2.5 12h19M12 2.5a14 14 0 0 1 0 19M12 2.5a14 14 0 0 0 0 19" />
    </svg>
  );
}
