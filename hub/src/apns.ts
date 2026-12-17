import type { ApnsEnvironment, NotifyPayload } from "./push.js";

export interface ApnsConfig {
  keyP8: string;
  keyId: string;
  teamId: string;
  bundleId: string;
}

export interface ApnsSendResult {
  ok: boolean;
  prune: boolean;
  status: number;
  reason?: string;
}

const TOKEN_TTL_SECONDS = 50 * 60;
const PRUNE_REASONS = new Set([
  "BadDeviceToken",
  "Unregistered",
  "DeviceTokenNotForTopic",
]);

interface CachedJwt {
  cacheKey: string;
  jwt: string;
  issuedAt: number;
}

let cachedJwt: CachedJwt | null = null;

export function resetApnsJwtCache(): void {
  cachedJwt = null;
}

export function readApnsConfig(env: {
  APNS_KEY_P8?: string;
  APNS_KEY_ID?: string;
  APNS_TEAM_ID?: string;
  APNS_BUNDLE_ID?: string;
}): ApnsConfig | null {
  const keyP8 = (env.APNS_KEY_P8 ?? "").replace(/\\n/g, "\n").trim();
  const keyId = (env.APNS_KEY_ID ?? "").trim();
  const teamId = (env.APNS_TEAM_ID ?? "").trim();
  const bundleId = (env.APNS_BUNDLE_ID ?? "com.hudack.crew").trim();
  if (!keyP8 || !keyId || !teamId || !bundleId) {
    return null;
  }
  return { keyP8, keyId, teamId, bundleId };
}

function base64UrlEncode(bytes: Uint8Array): string {
  let binary = "";
  for (let i = 0; i < bytes.length; i++) {
    binary += String.fromCharCode(bytes[i]!);
  }
  return btoa(binary)
    .replace(/\+/g, "-")
    .replace(/\//g, "_")
    .replace(/=+$/, "");
}

function base64UrlEncodeJson(value: unknown): string {
  return base64UrlEncode(new TextEncoder().encode(JSON.stringify(value)));
}

function decodePemPkcs8(pem: string): ArrayBuffer {
  const stripped = pem
    .replace(/-----BEGIN [A-Z0-9 ]+-----/g, "")
    .replace(/-----END [A-Z0-9 ]+-----/g, "")
    .replace(/\s+/g, "");
  const binary = atob(stripped);
  const bytes = new Uint8Array(binary.length);
  for (let i = 0; i < binary.length; i++) {
    bytes[i] = binary.charCodeAt(i);
  }
  return bytes.buffer;
}

export async function signApnsJwt(
  config: ApnsConfig,
  nowSeconds: number,
): Promise<string> {
  const cacheKey = `${config.teamId}:${config.keyId}:${config.keyP8.length}`;
  if (
    cachedJwt &&
    cachedJwt.cacheKey === cacheKey &&
    nowSeconds - cachedJwt.issuedAt < TOKEN_TTL_SECONDS
  ) {
    return cachedJwt.jwt;
  }

  const header = base64UrlEncodeJson({ alg: "ES256", kid: config.keyId });
  const payload = base64UrlEncodeJson({ iss: config.teamId, iat: nowSeconds });
  const signingInput = `${header}.${payload}`;

  const cryptoKey = await crypto.subtle.importKey(
    "pkcs8",
    decodePemPkcs8(config.keyP8),
    { name: "ECDSA", namedCurve: "P-256" },
    false,
    ["sign"],
  );
  // Web Crypto ECDSA returns IEEE P1363 raw (r || s) 64-byte signature, which
  // is the exact format JWS ES256 requires.
  const sigBuffer = await crypto.subtle.sign(
    { name: "ECDSA", hash: "SHA-256" },
    cryptoKey,
    new TextEncoder().encode(signingInput),
  );
  const signature = base64UrlEncode(new Uint8Array(sigBuffer));
  const jwt = `${signingInput}.${signature}`;
  cachedJwt = { cacheKey, jwt, issuedAt: nowSeconds };
  return jwt;
}

export async function sendApnsNotification(
  config: ApnsConfig,
  deviceToken: string,
  environment: ApnsEnvironment,
  notification: NotifyPayload,
  nowSeconds: number,
  fetchFn: typeof fetch = fetch,
): Promise<ApnsSendResult> {
  const jwt = await signApnsJwt(config, nowSeconds);
  const host =
    environment === "sandbox"
      ? "https://api.sandbox.push.apple.com"
      : "https://api.push.apple.com";

  const apsBody: Record<string, unknown> = {
    aps: {
      alert: {
        title: notification.title,
        body: notification.body,
      },
      sound: "default",
    },
    crew: {
      id: notification.id,
      agent: notification.agent,
      agent_id: notification.agent_id,
      computer: notification.computer,
    },
  };

  const response = await fetchFn(`${host}/3/device/${deviceToken}`, {
    method: "POST",
    headers: {
      authorization: `bearer ${jwt}`,
      "apns-topic": config.bundleId,
      "apns-push-type": "alert",
      "apns-priority": "10",
      "apns-collapse-id": notification.id.slice(0, 64),
      "content-type": "application/json",
    },
    body: JSON.stringify(apsBody),
  });

  if (response.status === 200) {
    return { ok: true, prune: false, status: 200 };
  }

  let reason: string | undefined;
  try {
    const parsed = (await response.json()) as { reason?: unknown };
    if (typeof parsed.reason === "string") {
      reason = parsed.reason;
    }
  } catch {
    // Non-JSON error body from APNs.
  }

  const prune =
    response.status === 410 || (reason !== undefined && PRUNE_REASONS.has(reason));
  return { ok: false, prune, status: response.status, reason };
}
