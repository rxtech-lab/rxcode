export function FlowcyLogo({ className = "h-7 w-7" }: { className?: string }) {
  return (
    <svg
      xmlns="http://www.w3.org/2000/svg"
      viewBox="0 0 100 100"
      fill="none"
      className={className}
      aria-hidden="true"
    >
      <rect width="100" height="100" rx="22" fill="#151c27" />
      <g fill="#32cd32">
        <path d="M40 46V36C40 24 50 14 62 14H76V18C76 24 71 29 65 29H62C52 29 48 42 40 46Z" />
        <path d="M25 88V80C25 78 26 77 29 76C35 74 37 70 37 64V62C37 49 47 40 60 40H73V43C73 49 68 54 62 54H59C54 54 51 57 51 62V65C51 78 42 88 30 88Z" />
      </g>
    </svg>
  );
}

export function Brand({
  className = "",
  foldWordmark = false,
}: {
  className?: string;
  foldWordmark?: boolean;
}) {
  return (
    <span className={`inline-flex items-center gap-2.5 ${className}`}>
      <FlowcyLogo className="h-7 w-7 shrink-0" />
      <span
        data-fold={foldWordmark ? "" : undefined}
        className="font-display text-xl font-bold tracking-[-0.04em] text-[#151c27] whitespace-nowrap"
      >
        Flowcy Desktop
      </span>
    </span>
  );
}
