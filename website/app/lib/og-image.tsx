import { ImageResponse } from "next/og";
import { BRAND_ICON_DATA_URL } from "./brand-icon";

export const OG_SIZE = { width: 1200, height: 630 };
const DEFAULT_TITLE = "Your native coding agent workspace.";

export function renderOgImage(
  title = DEFAULT_TITLE,
  description = "Mac, Remote Linux Runtime & Mobile · Claude Code, Codex & ACP"
): ImageResponse {
  return new ImageResponse(
    (
      <div
        style={{
          background: "#ffffff",
          width: "100%",
          height: "100%",
          display: "flex",
          flexDirection: "column",
          alignItems: "center",
          justifyContent: "center",
          fontFamily: "system-ui, sans-serif",
          padding: "72px",
          position: "relative",
        }}
      >
        <div
          style={{
            position: "absolute",
            inset: "28px",
            borderRadius: "44px",
            border: "3px solid #151c27",
            background: "#f4f8f3",
            display: "flex",
          }}
        />

        <div
          style={{
            position: "relative",
            display: "flex",
            alignItems: "center",
            gap: "18px",
            marginBottom: "36px",
          }}
        >
          {/* eslint-disable-next-line @next/next/no-img-element */}
          <img
            src={BRAND_ICON_DATA_URL}
            width={88}
            height={88}
            alt=""
            style={{ borderRadius: "20px" }}
          />
          <span
            style={{
              color: "#151c27",
              fontSize: "56px",
              fontWeight: 700,
              letterSpacing: "-2.5px",
            }}
          >
            Flowcy Desktop
          </span>
        </div>

        <div
          style={{
            position: "relative",
            color: "#151c27",
            fontSize: "58px",
            fontWeight: 700,
            textAlign: "center",
            lineHeight: 1.12,
            letterSpacing: "-2px",
            maxWidth: "960px",
            display: "flex",
            flexDirection: "column",
            alignItems: "center",
          }}
        >
          {title === DEFAULT_TITLE ? (
            <div style={{ display: "flex", flexDirection: "column", alignItems: "center" }}>
              <div style={{ display: "flex" }}>Your native coding</div>
              <div
                style={{
                  display: "flex",
                  background: "#b4f36b",
                  padding: "4px 20px",
                  borderRadius: "18px",
                  marginTop: "8px",
                }}
              >
                agent workspace.
              </div>
            </div>
          ) : (
            title
          )}
        </div>

        <div
          style={{
            position: "relative",
            color: "#434d5e",
            fontSize: "24px",
            marginTop: "32px",
            fontWeight: 500,
            display: "flex",
            alignItems: "center",
          }}
        >
          {description}
        </div>
      </div>
    ),
    { ...OG_SIZE }
  );
}
