import path from "node:path";

export { KIOSK_LOGO_URL } from "@/lib/kiosk-logo-url";

/**
 * Where the uploaded screensaver logo is stored.
 *
 * KIOSK_LOGO_PATH lets a release-directory install keep the logo outside the release
 * (e.g. /opt/pricechecker/shared/public/kiosk-screensaver.png) so it survives updates.
 * The default is the location used before 1.3.0, so single-checkout installs keep
 * their logo without any change.
 */
export function getKioskLogoPath(): string {
  const configured = process.env.KIOSK_LOGO_PATH?.trim();
  return configured
    ? path.resolve(configured)
    : path.join(process.cwd(), "public", "kiosk-screensaver.png");
}

/** Content type by file signature (uploads are checked to be PNG, JPEG or WEBP). */
export function imageContentType(bytes: Uint8Array): string | null {
  const ascii = (from: number, to: number) => String.fromCharCode(...bytes.subarray(from, to));
  if (bytes.length > 8 && bytes[0] === 0x89 && ascii(1, 4) === "PNG") return "image/png";
  if (bytes.length > 3 && bytes[0] === 0xff && bytes[1] === 0xd8 && bytes[2] === 0xff) {
    return "image/jpeg";
  }
  if (bytes.length > 12 && ascii(0, 4) === "RIFF" && ascii(8, 12) === "WEBP") return "image/webp";
  return null;
}
