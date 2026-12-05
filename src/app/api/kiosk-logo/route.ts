import { readFile } from "node:fs/promises";
import { getKioskLogoPath, imageContentType } from "@/lib/kiosk-logo";

export const dynamic = "force-dynamic";

/**
 * The uploaded kiosk screensaver logo (unauthenticated: the kiosk shows it).
 * Read from KIOSK_LOGO_PATH on every request, so a new upload shows up without a
 * restart and the file can live outside the release directory. 404 when none has
 * been uploaded; the kiosk then falls back to /logo.svg.
 */
export async function GET() {
  let bytes: Uint8Array;
  try {
    bytes = new Uint8Array(await readFile(getKioskLogoPath()));
  } catch {
    return new Response("Not found", { status: 404, headers: { "Cache-Control": "no-store" } });
  }
  const contentType = imageContentType(bytes);
  if (!contentType) {
    return new Response("Not found", { status: 404, headers: { "Cache-Control": "no-store" } });
  }
  return new Response(Buffer.from(bytes), {
    status: 200,
    headers: {
      "Content-Type": contentType,
      // The kiosk adds ?v=<upload time>; revalidate so a new upload is picked up.
      "Cache-Control": "no-cache",
      "X-Content-Type-Options": "nosniff",
    },
  });
}
