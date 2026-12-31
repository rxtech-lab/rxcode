import type { Metadata } from "next";
import Link from "next/link";
import { Brand } from "../brand";

const SITE_URL = process.env.NEXT_PUBLIC_SITE_URL ?? "https://code.rxlab.app";
const MOBILE_APP_STORE_ID =
  process.env.RXCODE_MOBILE_APP_STORE_ID ??
  process.env.NEXT_PUBLIC_RXCODE_MOBILE_APP_STORE_ID;

type PairPageProps = {
  searchParams: Promise<Record<string, string | string[] | undefined>>;
};

export async function generateMetadata({
  searchParams,
}: PairPageProps): Promise<Metadata> {
  const params = await searchParams;
  const pairURL = pairURLFromSearchParams(params);

  return {
    title: "Pair with Flowcy Desktop",
    description: "Open Flowcy to pair this device with Flowcy Desktop or a remote Linux runtime.",
    robots: {
      index: false,
      follow: false,
    },
    itunes: MOBILE_APP_STORE_ID
      ? {
          appId: MOBILE_APP_STORE_ID,
          appArgument: pairURL,
        }
      : undefined,
  };
}

export default async function PairPage({ searchParams }: PairPageProps) {
  const params = await searchParams;
  const pairURL = pairURLFromSearchParams(params);
  const relayURL = first(params.relay);

  return (
    <main className="flex min-h-screen items-center justify-center bg-white px-6 py-16 text-[#151c27]">
      <section className="w-full max-w-lg">
        <Link href="/">
          <Brand />
        </Link>

        <div className="mt-8 rounded-[32px] border-2 border-[#151c27] bg-[#f4f8f3] p-7">
          <span className="inline-flex rounded-full border border-[#151c27] bg-[#b4f36b] px-3 py-0.5 font-mono text-[11px] font-semibold uppercase tracking-widest text-[#151c27]">
            Pairing link
          </span>
          <h1 className="mt-4 font-display text-3xl font-semibold tracking-[-0.03em] text-[#151c27]">
            Open Flowcy
          </h1>
          <p className="mt-3 leading-relaxed text-[#434d5e]">
            If Flowcy is installed on this device, this link opens the app and
            starts pairing with Flowcy Desktop or your remote Linux runtime. If
            it is not installed, Safari can show the App Store banner.
          </p>

          {relayURL ? (
            <div className="mt-5 rounded-2xl border border-[#151c27]/20 bg-white p-4">
              <p className="font-mono text-[10px] font-semibold uppercase tracking-widest text-[#575e70]">
                Relay URL
              </p>
              <p className="mt-1.5 break-all font-mono text-xs text-[#151c27]">
                {relayURL}
              </p>
            </div>
          ) : null}

          <a
            href={pairURL}
            className="mt-6 inline-flex w-full items-center justify-center rounded-full bg-[#151c27] px-5 py-3.5 text-sm font-semibold text-white transition-colors hover:bg-[#2b3949]"
          >
            Open Flowcy
          </a>
        </div>
      </section>
    </main>
  );
}

function pairURLFromSearchParams(
  params: Record<string, string | string[] | undefined>
) {
  const url = new URL("/pair", SITE_URL);
  const token = first(params.token);
  const relay = first(params.relay);

  if (token) {
    url.searchParams.set("token", token);
  }
  if (relay) {
    url.searchParams.set("relay", relay);
  }

  return url.toString();
}

function first(value: string | string[] | undefined) {
  return Array.isArray(value) ? value[0] : value;
}
