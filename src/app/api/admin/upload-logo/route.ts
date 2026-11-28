import { mkdir, writeFile } from "node:fs/promises";
import path from "node:path";
import { NextResponse } from "next/server";
import {
  adminApiGuard,
  getAdminContext,
  logAdminAction,
  type AdminContext,
} from "@/lib/admin-audit";
import { setKioskScreensaverImageUploadedAt } from "@/lib/app-settings-repository";

const ROUTE = "/api/admin/upload-logo";
const MAX_FILE_SIZE = 5 * 1024 * 1024;
const ALLOWED_TYPES = new Set([
  "image/png",
  "image/jpeg",
  "image/webp",
]);

/** PNG, JPEG, or WEBP by magic bytes. */
function isRasterImage(b: Uint8Array): boolean {
  const ascii = (from: number, to: number) => String.fromCharCode(...b.subarray(from, to));
  const png = b.length > 8 && b[0] === 0x89 && ascii(1, 4) === "PNG";
  const jpeg = b.length > 3 && b[0] === 0xff && b[1] === 0xd8 && b[2] === 0xff;
  const webp = b.length > 12 && ascii(0, 4) === "RIFF" && ascii(8, 12) === "WEBP";
  return png || jpeg || webp;
}

function logUpload(
  ctx: AdminContext,
  status: number,
  level: "success" | "error" | "info",
  message: string,
  detail?: Record<string, unknown> | null,
  extra?: { outcome?: string; reason?: string },
) {
  logAdminAction(ctx, { route: ROUTE, method: "POST", status, level, message, detail, ...extra });
}

export async function POST(request: Request) {
  const denied = await adminApiGuard();
  if (denied) return denied;
  const ctx = await getAdminContext(request);
  let formData: FormData;
  try {
    formData = await request.formData();
  } catch {
    logUpload(ctx, 400, "error", "Logo upload failed: could not parse form data");
    return NextResponse.json({ error: "Invalid form data" }, { status: 400 });
  }

  const file = formData.get("file");
  if (!file || !(file instanceof File)) {
    logUpload(ctx, 400, "error", "Logo upload failed: no file provided");
    return NextResponse.json({ error: "No image file provided" }, { status: 400 });
  }

  if (file.size > MAX_FILE_SIZE) {
    logUpload(ctx, 400, "error", "Logo upload rejected: file too large", {
      fileName: file.name,
      fileSize: file.size,
    });
    return NextResponse.json({ error: "File too large. Max size is 5 MB." }, { status: 400 });
  }

  if (!ALLOWED_TYPES.has(file.type)) {
    logUpload(ctx, 400, "error", "Logo upload rejected: unsupported file type", {
      fileName: file.name,
      mimeType: file.type,
    });
    return NextResponse.json(
      { error: "Use a PNG, JPG, or WEBP image." },
      { status: 400 },
    );
  }

  const bytes = new Uint8Array(await file.arrayBuffer());
  // The browser-supplied MIME type is not trusted; check the file signature too.
  if (!isRasterImage(bytes)) {
    logUpload(ctx, 400, "error", "Logo upload rejected: file content is not a PNG, JPG, or WEBP image", {
      fileName: file.name,
      mimeType: file.type,
    });
    return NextResponse.json({ error: "Use a PNG, JPG, or WEBP image." }, { status: 400 });
  }

  try {
    const publicDir = path.join(process.cwd(), "public");
    const destination = path.join(publicDir, "kiosk-screensaver.png");

    await mkdir(publicDir, { recursive: true });
    await writeFile(destination, bytes);
  } catch (error) {
    const message = error instanceof Error ? error.message : "write failed";
    logUpload(ctx, 500, "error", "Logo upload failed: could not save image", {
      fileName: file.name,
      message,
    });
    return NextResponse.json({ error: "Could not save image" }, { status: 500 });
  }

  const uploadedAt = Date.now();
  setKioskScreensaverImageUploadedAt(uploadedAt);

  logUpload(ctx, 200, "success", "Kiosk logo uploaded", {
    fileName: file.name,
    mimeType: file.type,
    fileSize: file.size,
  });

  return NextResponse.json({
    success: true,
    fileName: file.name,
    assetPath: "/kiosk-screensaver.png",
    uploadedAt,
  });
}
