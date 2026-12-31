import { renderOgImage } from "./lib/og-image";

export const runtime = "edge";

export const alt = "Flowcy Desktop — Your native coding agent workspace.";
export const size = { width: 1200, height: 630 };
export const contentType = "image/png";

export default function Image() {
  return renderOgImage();
}
