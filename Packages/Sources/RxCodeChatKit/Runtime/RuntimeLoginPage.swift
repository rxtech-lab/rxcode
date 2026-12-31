import Foundation

/// The listener serves one document and stops. Keep all artwork inline and
/// keep the provider's URL, credentials and error details out of the page.
nonisolated enum RuntimeLoginPage {
    static func response(hasError: Bool) -> Data {
        let body = page(hasError: hasError)
        let headers = [
            "HTTP/1.1 200 OK",
            "Content-Type: text/html; charset=utf-8",
            "Content-Length: \(body.utf8.count)",
            "Cache-Control: no-store",
            "Referrer-Policy: no-referrer",
            "X-Content-Type-Options: nosniff",
            "Content-Security-Policy: default-src 'none'; style-src 'unsafe-inline'; base-uri 'none'; frame-ancestors 'none'",
            "Connection: close",
        ]
        return Data((headers.joined(separator: "\r\n") + "\r\n\r\n" + body).utf8)
    }

    private static func page(hasError: Bool) -> String {
        // The remote provider still has to confirm sign-in after this handoff.
        let title = hasError ? "Sign-in interrupted" : "Continue in Flowcy"
        let message = hasError
            ? "Return to the app to review the issue and try again."
            : "Check your sign-in status in the app."
        let symbol = hasError ? "M12 6v7m0 4v.1" : "m5.5 12 4.3 4.3L18.5 7.6"
        return """
        <!doctype html>
        <html lang="en">
        <head>
          <meta charset="utf-8">
          <meta name="viewport" content="width=device-width, initial-scale=1">
          <meta name="color-scheme" content="light dark">
          <title>\(title)</title>
          <style>
            :root {
              color-scheme: light dark;
              --ink: #102744; --secondary: #385470; --button: #0c2a48; --label: white;
              --sky: #a0d6f3; --haze: #edfaff; --glow: #fff3d8;
              --far: #87bad0; --peaks: #5086a9; --snow: #f0fdff; --ridge: #367498;
              --woods: #1b526b; --shore: #0c3249; --water: #76bbce;
            }
            @media (prefers-color-scheme: dark) {
              :root {
                --ink: #f4faff; --secondary: #bed3e7; --button: #61f4cf; --label: #04283a;
                --sky: #030d24; --haze: #103660; --glow: #57d6ce;
                --far: #347997; --peaks: #164065; --snow: #68b7c9; --ridge: #0b3051;
                --woods: #08203c; --shore: #031124; --water: #125177;
              }
            }
            * { box-sizing: border-box }
            body {
              margin: 0; min-height: 100vh; min-height: 100svh; position: relative; isolation: isolate;
              display: grid; place-items: center; padding: 32px 20px max(32px, 17svh);
              --land-height: min(52%, 32vw + 90px);
              background: linear-gradient(var(--sky), var(--haze) calc(100% - var(--land-height) * .67),
                var(--glow) calc(100% - var(--land-height) * .4));
              color: var(--ink); text-align: center; font-family: -apple-system, BlinkMacSystemFont, "Segoe UI", sans-serif;
            }
            .scene { position: absolute; inset: 0; z-index: -1; overflow: hidden; pointer-events: none }
            .sky { position: absolute; inset: 0;
              mask-image: radial-gradient(ellipse at 50% 44%, transparent 32%, black 66%) }
            @media (prefers-color-scheme: light) { .sky { opacity: .4 } }
            .land { position: absolute; left: 0; bottom: 0; width: 100%; height: var(--land-height); overflow: visible }
            @media (min-aspect-ratio: 2/1) {
              #pine { transform: scale(.85, 1.35) }
              .cabin { transform-box: fill-box; transform-origin: 50% 82%; transform: scale(.76, 1.35) }
            }
            .icon {
              position: relative; width: 84px; margin: auto auto 30px; border-radius: 24%;
              background: linear-gradient(145deg, #23466d, #041438 68%);
              box-shadow: inset 0 1px 2px #ffffff75, 0 12px 26px #04143838, 0 0 54px #76ffeb42;
            }
            .icon svg { display: block; width: 100% }
            .icon .badge {
              position: absolute; right: -7%; bottom: -5%; width: 40%; border-radius: 50%; padding: 6%;
              background: \(hasError ? "#ffce85" : "#61f4cf"); color: #092440;
              box-shadow: 0 0 0 3px #092440, 0 3px 6px #03143340;
            }
            h1 { font-size: clamp(1.85rem, 5vw, 3.25rem); line-height: 1.1; font-weight: 700;
              letter-spacing: -.015em; margin: 0; text-wrap: balance }
            p { color: var(--secondary); font-size: clamp(1rem, 2vw, 1.125rem);
              line-height: 1.5; margin: 14px auto 32px; text-wrap: balance }
            a {
              display: inline-flex; align-items: center; gap: 12px; padding: 0 26px; min-height: 52px;
              border-radius: 16px; font-size: 1rem; font-weight: 620; text-decoration: none;
              color: var(--label); background: var(--button); box-shadow: 0 6px 22px #04203a24;
            }
            a:hover { filter: brightness(1.08) }
            a:focus-visible { outline: 3px solid var(--ink); outline-offset: 5px }
            small { display: block; font-size: .875rem; color: var(--secondary); margin-top: 18px }
            @media (max-width: 600px) {
              .sky { mask-image: linear-gradient(black, transparent 32%, transparent 75%, black) }
              body { --land-height: min(33%, 48vw) }
              .icon { width: 72px }
              h1 { font-size: clamp(1.5rem, 8vw, 1.95rem) }
            }
            @media (max-height: 650px) {
              body { padding-block: 24px max(84px, 19svh) }
              .icon { width: 60px; margin-bottom: 18px }
              h1 { font-size: clamp(1.5rem, 7vw, 2.25rem) }
              p { margin: 8px auto 20px }
              a { min-height: 46px }
              small { margin-top: 12px }
            }
            @media (max-height: 480px) {
              body { --land-height: min(46%, 18vw + 12px, max(100px, 100svh - 240px)) }
            }
            @media (prefers-reduced-motion: no-preference) {
              a { transition: transform .2s }
              a:hover { transform: translateY(-2px) }
              a:active { transform: translateY(1px) }
            }
          </style>
        </head>
        <body>
          <div class="scene" aria-hidden="true">\(landscape)</div>
          <main>
            <div class="icon" aria-hidden="true">
              <svg viewBox="0 0 1254 1254">
                <path d="M450 510 518 549V752L698 850 310 1072Q285 1086 285 1057V620Q285 610 295 604Z" fill="#00cfbb"/>
                <path d="M714 416Q714 409 721 413L1033 594Q1073 617 1036 655L698 850 518 752 714 641Z" fill="#c7e8ff"/>
                <path d="M310 179 688 397Q699 403 699 416V648L296 429Q285 423 285 411V193Q285 168 310 179Z" fill="#4df5c7"/>
              </svg>
              <svg class="badge" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="3"
                stroke-linejoin="round" stroke-linecap="round"><path d="\(symbol)"/></svg>
            </div>
            <h1>\(title)</h1>
            <p>\(message)</p>
            <a href="rxcode://">Open Flowcy
              <svg aria-hidden="true" width="18" height="18" viewBox="0 0 24 24" fill="none"
                stroke="currentColor" stroke-linecap="round" stroke-width="2.2"><path d="M5 19 19 5M6 5h13v13"/></svg>
            </a>
            <small>You can safely close this tab.</small>
          </main>
        </body>
        </html>
        """
    }

    private static let landscape = """
    <svg class="sky" width="100%" height="100%">
      <defs>
        <pattern id="stars" width="347" height="231" patternUnits="userSpaceOnUse" fill="white">
          <circle cx="26" cy="56" r="1"/><circle cx="172" cy="149" r="1.3"/><circle cx="318" cy="28" r=".9"/>
          <path d="M66 130h2m57 76h1M92 31h1m30 66h1M212 6h2m31 160h1m12-105h2m47 58h1M12 208h1m288-4h2"
            stroke="white" opacity=".7"/>
        </pattern>
        <linearGradient id="aurora" x2="0" y2="1">
          <stop stop-color="#13efc6" stop-opacity="0"/><stop offset=".78" stop-color="#22fbc7" stop-opacity=".26"/>
          <stop offset="1" stop-color="#55ffe6" stop-opacity=".7"/>
        </linearGradient>
        <linearGradient id="trail"><stop stop-color="white"/><stop offset="1" stop-color="white" stop-opacity="0"/></linearGradient>
        <path id="star" d="M0-6Q0 0 5 0Q0 0 0 6Q0 0-5 0Q0 0 0-6" fill="#dbfaff"/>
      </defs>
      <svg viewBox="0 0 1440 900" preserveAspectRatio="none">
        <g fill="url(#aurora)">
          <path d="M0 0H1120C560 74 414 420 0 550Z"/>
          <path opacity=".65" d="M0 50H820C284 166 212 397 0 446Z"/>
          <path d="M1440 0H940C1330 60 1140 380 1440 446Z"/>
          <path opacity=".6" d="M1440 98H1060Q1360 119 1440 342Z"/>
        </g>
      </svg>
      <rect width="100%" height="72%" fill="url(#stars)" opacity=".75"/>
      <use href="#star" x="12%" y="32%"/><use href="#star" x="69%" y="19%"/><use href="#star" x="86%" y="44%"/>
      <svg x="17%" y="10%" width="18%" height="10%" viewBox="0 0 134 65"><path d="M0 65 134 0 3 65" fill="url(#trail)"/></svg>
    </svg>
    <svg class="land" viewBox="0 0 1440 480" preserveAspectRatio="none">
      <defs>
        <radialGradient id="light">
          <stop stop-color="#ffb151" stop-opacity=".6"/><stop offset="1" stop-color="#ffb151" stop-opacity="0"/>
        </radialGradient>
        <linearGradient id="lake" x2="0" y2="1">
          <stop stop-color="var(--glow)"/><stop offset=".48" stop-color="var(--water)"/>
          <stop offset="1" stop-color="var(--peaks)"/>
        </linearGradient>
        <path id="pine" d="M0-83-6-58-3-60-11-40-6-42-15-23-9-25-20-7-2-10-2 0H2V-10L19-7 8-26 15-23 6-42 11-40 3-60 6-58Z"/>
        <g id="grove">
          <use href="#pine"/><use href="#pine" transform="translate(17) scale(.64)"/>
          <use href="#pine" transform="translate(34) scale(.89)"/><use href="#pine" transform="translate(47) scale(.52)"/>
        </g>
        <g id="ridge">
          <path fill="var(--far)" d="M0 151 374 125 420 155 434 151 561 244 609 229 709 264 801 236 825 242 983 151 1092 198 1440 52V320H0Z"/>
          <path fill="var(--peaks)" d="M0 64 65 102 187 30 222 78 245 84 279 123 298 118 391 194 456 213 595 291 649 300 787 300 914 247 965 235 1070 152 1102 141 1211 45 1244 87 1261 81 1330 143 1440 88V320H0Z"/>
          <path fill="var(--snow)" d="M65 102 187 30 222 78 245 84 279 123 236 100 243 123 193 66 200 99 178 69 119 103 155 69Z
            M1070 152 1102 141 1211 45 1244 87 1261 81 1330 143 1258 105 1267 126 1218 81 1230 121 1203 91 1144 154 1160 119Z"/>
          <path fill="var(--ridge)" d="M0 37 89 121 108 124 211 193 314 154 392 224 424 225 520 270 650 309H765L900 287 1053 217 1096 212 1210 169 1280 191 1440 39V320H0Z"/>
          <path fill="var(--woods)" d="M0 123Q116 191 246 233T543 311L419 318H0ZM1440 142Q1261 191 1166 254T865 311L971 318H1440Z"/>
        </g>
      </defs>
      <use href="#ridge"/>
      <path fill="url(#lake)" d="M0 320H1440V480H0Z"/>
      <use href="#ridge" transform="translate(0 480) scale(1 -.5)" opacity=".42"/>
      <path stroke="var(--glow)" opacity=".55" d="M342 323h680m-227 6h-93m-97 9h131m-466 6h350m128 5h118m-193 8h72m-121 11h76m-113 7h62m-9 21h133m-121 24h52m-180 34h164"/>
      <g fill="var(--shore)">
        <path d="M0 218Q180 291 355 333L491 355 0 379ZM1440 212Q1334 251 1270 287T897 364L1440 390Z"/>
        <use href="#grove" transform="translate(28 254) scale(2.5)"/>
        <use href="#grove" transform="translate(143 295) scale(1.45)"/>
        <use href="#grove" transform="translate(223 320) scale(.95)"/>
        <use href="#grove" transform="translate(296 330) scale(.6)"/>
        <use href="#grove" transform="translate(358 348) scale(.36)"/>
        <use href="#grove" transform="translate(1427 254) scale(-2.2 2.2)"/>
        <use href="#grove" transform="translate(1322 290) scale(-1.35 1.35)"/>
        <use href="#grove" transform="translate(1242 318) scale(-.8 .8)"/>
        <use href="#grove" transform="translate(1086 346) scale(.7)"/>
        <use href="#grove" transform="translate(984 364) scale(.42)"/>
      </g>
      <g class="cabin">
        <path fill="var(--shore)" d="M1118 309 1150 280H1196L1221 310H1214V337H1124V309ZM1173 282V268H1183V282Z"/>
        <path d="M1118 309 1150 280H1196L1221 310H1178L1150 280" fill="var(--ridge)" stroke="var(--snow)" stroke-width="2"/>
        <path fill="#fff" opacity=".24" d="M1178 266C1191 244 1149 247 1150 213C1138 246 1178 249 1178 266"/>
        <ellipse fill="url(#light)" cx="1169" cy="318" rx="64" ry="34"/>
        <path fill="#ffda83" d="M1139 311h7v11h-7zm11 0h7v11h-7zm34 2h17v8h-17z"/>
      </g>
      <path fill="var(--shore)" opacity=".75" d="M0 379 491 355 202 394 0 453ZM1440 390 897 364 1180 414 1440 463Z"/>
      <path stroke="#ffd37a" stroke-width="2" opacity=".75" d="M1133 373h25m18 2h35m-64 5h17m-38 5h22m16 7h14m-44 10h12"/>
    </svg>
    """
}
