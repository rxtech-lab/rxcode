"use client";

import { useEffect, useRef, useSyncExternalStore, type ReactNode } from "react";

const reducedQuery = "(prefers-reduced-motion: reduce)";
const stillQuery = `${reducedQuery}, (max-height: 630px)`;

function useMedia(query: string) {
  return useSyncExternalStore(
    (notify) => {
      const media = window.matchMedia(query);
      media.addEventListener("change", notify);
      return () => media.removeEventListener("change", notify);
    },
    () => window.matchMedia(query).matches,
    () => false
  );
}

export const useReducedMotion = () => useMedia(reducedQuery);
export const useStillScenes = () => useMedia(stillQuery);

export type ScrollMode = "pin" | "enter" | "cross" | "leave" | "read";

function rawProgress(mode: ScrollMode, top: number, height: number, view: number) {
  switch (mode) {
    case "pin":
      return -top / Math.max(1, height - view);
    case "enter":
      return (view - top) / (view * 0.8);
    case "cross":
      return (view - top) / (view + height);
    case "leave":
      return -top / Math.max(1, height);
    case "read":
      return (view * 0.82 - top) / (height + view * 0.3);
  }
}

export function useScrollProgress<T extends HTMLElement>(
  mode: ScrollMode,
  onProgress: (progress: number, element: T) => void
) {
  const ref = useRef<T>(null);
  const callbackRef = useRef(onProgress);

  useEffect(() => {
    callbackRef.current = onProgress;
  }, [onProgress]);

  useEffect(() => {
    const element = ref.current;
    if (!element) return;
    let frame = 0;
    let previous = -1;

    function measure() {
      frame = 0;
      if (!element) return;
      const { top, height } = element.getBoundingClientRect();
      const progress = Math.min(
        1,
        Math.max(0, rawProgress(mode, top, height, window.innerHeight))
      );
      if (progress === previous) return;
      previous = progress;
      callbackRef.current(progress, element);
    }

    function schedule() {
      if (document.hidden) measure();
      else frame ||= requestAnimationFrame(measure);
    }

    measure();
    window.addEventListener("scroll", schedule, { passive: true });
    window.addEventListener("resize", schedule);
    return () => {
      window.removeEventListener("scroll", schedule);
      window.removeEventListener("resize", schedule);
      cancelAnimationFrame(frame);
    };
  }, [mode]);

  return ref;
}

export function Scrolled({
  as: Tag = "div",
  mode,
  ...props
}: {
  as?: "div" | "section" | "ol";
  mode: ScrollMode;
  id?: string;
  className?: string;
  children: ReactNode;
  "aria-labelledby"?: string;
}) {
  const ref = useScrollProgress<HTMLElement>(mode, (progress, element) => {
    element.style.setProperty("--p", progress.toFixed(4));
  });
  return <Tag ref={ref as React.Ref<never>} {...props} />;
}
