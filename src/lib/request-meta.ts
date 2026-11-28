import { randomUUID } from "node:crypto";

export type RequestMeta = {
  requestId: string;
  clientIp: string | null;
  startedAt: number;
};

type HeaderSource = { get(name: string): string | null };

const REQUEST_ID_PATTERN = /^[A-Za-z0-9._:-]{1,100}$/;

/**
 * Client IP as seen behind nginx. X-Real-IP is preferred because nginx sets it to
 * $remote_addr (not client-controllable); the first X-Forwarded-For hop is the
 * fallback for direct LAN access, where Next.js fills XFF from the socket.
 * Used for display/audit and the best-effort per-IP login throttle only; on direct
 * LAN access (not via nginx) the header is client-controlled, so never rely on it
 * alone for an auth decision.
 */
export function clientIpFromHeaders(headers: HeaderSource): string | null {
  const realIp = headers.get("x-real-ip")?.trim();
  if (realIp) return realIp.slice(0, 64);
  const forwarded = headers.get("x-forwarded-for");
  if (forwarded) {
    const first = forwarded.split(",")[0]?.trim();
    if (first) return first.slice(0, 64);
  }
  return null;
}

/** Reuse an upstream request id (nginx $request_id / x-request-id) when sane, else mint one. */
export function requestIdFromHeaders(headers: HeaderSource): string {
  const incoming = headers.get("x-request-id")?.trim();
  if (incoming && REQUEST_ID_PATTERN.test(incoming)) return incoming;
  return randomUUID();
}

export function getRequestMeta(request: Request | { headers: HeaderSource }): RequestMeta {
  return {
    requestId: requestIdFromHeaders(request.headers),
    clientIp: clientIpFromHeaders(request.headers),
    startedAt: performance.now(),
  };
}

export function elapsedMs(meta: RequestMeta): number {
  return Math.max(0, Math.round(performance.now() - meta.startedAt));
}

const SENSITIVE_KEY = /pass(word)?|secret|token|api[-_]?key|sync[-_]?key|authorization|cookie|credential/i;

/** Max bytes of request payload stored with a rejected request. */
export const PAYLOAD_CAPTURE_LIMIT = 8 * 1024;

function redactValue(value: unknown, depth: number): unknown {
  if (depth > 8) return "[depth limit]";
  if (Array.isArray(value)) return value.map((v) => redactValue(v, depth + 1));
  if (value && typeof value === "object") {
    const out: Record<string, unknown> = {};
    for (const [k, v] of Object.entries(value as Record<string, unknown>)) {
      out[k] = SENSITIVE_KEY.test(k) ? "[redacted]" : redactValue(v, depth + 1);
    }
    return out;
  }
  return value;
}

/**
 * Serialize a request payload for audit storage: secret-looking keys are redacted
 * and the result is capped at PAYLOAD_CAPTURE_LIMIT bytes (marked when truncated).
 */
export function capturePayload(payload: unknown): string | null {
  if (payload === undefined) return null;
  let text: string;
  if (typeof payload === "string") {
    text = payload;
  } else {
    try {
      text = JSON.stringify(redactValue(payload, 0), null, 2);
    } catch {
      return null;
    }
  }
  if (text == null) return null;
  const bytes = Buffer.byteLength(text, "utf8");
  if (bytes <= PAYLOAD_CAPTURE_LIMIT) return text;
  const truncated = Buffer.from(text, "utf8")
    .subarray(0, PAYLOAD_CAPTURE_LIMIT)
    .toString("utf8")
    .replace(/�$/, "");
  return `${truncated}\n…[truncated, ${bytes} bytes total]`;
}
