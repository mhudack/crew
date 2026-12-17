export type PushTarget = "all" | "desktop" | "phone";
export type ApnsEnvironment = "production" | "sandbox";

export interface PushDevicePayload {
  device_token: string;
  platform: "ios";
  environment: ApnsEnvironment;
  label: string;
}

export interface NotifyPayload {
  id: string;
  title: string;
  body: string;
  target: PushTarget;
  agent: string;
  agent_id: string;
  computer: string;
}

export type ValidationResult<T> =
  | { ok: true; data: T }
  | { ok: false; message: string };

const DEVICE_TOKEN_RE = /^[0-9a-f]{32,256}$/i;
const ID_RE = /^[A-Za-z0-9._:-]{4,128}$/;

export function validatePushDevicePayload(
  raw: unknown,
): ValidationResult<PushDevicePayload> {
  if (!raw || typeof raw !== "object" || Array.isArray(raw)) {
    return { ok: false, message: "Body must be a JSON object." };
  }
  const obj = raw as Record<string, unknown>;
  const token =
    typeof obj.device_token === "string"
      ? obj.device_token.trim().toLowerCase()
      : "";
  if (!DEVICE_TOKEN_RE.test(token)) {
    return {
      ok: false,
      message: "device_token must be a 32–256 character hex string.",
    };
  }

  const platformRaw =
    typeof obj.platform === "string" ? obj.platform.trim().toLowerCase() : "ios";
  if (platformRaw !== "ios") {
    return { ok: false, message: "platform must be 'ios'." };
  }

  const envRaw =
    typeof obj.environment === "string"
      ? obj.environment.trim().toLowerCase()
      : "production";
  if (envRaw !== "production" && envRaw !== "sandbox") {
    return {
      ok: false,
      message: "environment must be 'production' or 'sandbox'.",
    };
  }

  const label =
    typeof obj.label === "string" ? obj.label.trim().slice(0, 128) : "";

  return {
    ok: true,
    data: {
      device_token: token,
      platform: "ios",
      environment: envRaw,
      label,
    },
  };
}

export function validateUnregisterDevicePayload(
  raw: unknown,
): ValidationResult<{ device_token: string }> {
  if (!raw || typeof raw !== "object" || Array.isArray(raw)) {
    return { ok: false, message: "Body must be a JSON object." };
  }
  const obj = raw as Record<string, unknown>;
  const token =
    typeof obj.device_token === "string"
      ? obj.device_token.trim().toLowerCase()
      : "";
  if (!DEVICE_TOKEN_RE.test(token)) {
    return {
      ok: false,
      message: "device_token must be a 32–256 character hex string.",
    };
  }
  return { ok: true, data: { device_token: token } };
}

export function validateNotifyPayload(
  raw: unknown,
  fallbackId: string,
): ValidationResult<NotifyPayload> {
  if (!raw || typeof raw !== "object" || Array.isArray(raw)) {
    return { ok: false, message: "Body must be a JSON object." };
  }
  const obj = raw as Record<string, unknown>;
  const body =
    typeof obj.body === "string"
      ? obj.body.trim()
      : typeof obj.message === "string"
        ? obj.message.trim()
        : "";
  if (!body) {
    return { ok: false, message: "body (or message) must be non-empty." };
  }
  if (body.length > 500) {
    return { ok: false, message: "body must be at most 500 characters." };
  }

  const titleRaw = typeof obj.title === "string" ? obj.title.trim() : "";
  const title = (titleRaw || "Crew").slice(0, 120);

  const targetRaw =
    typeof obj.target === "string" ? obj.target.trim().toLowerCase() : "all";
  if (targetRaw !== "all" && targetRaw !== "desktop" && targetRaw !== "phone") {
    return {
      ok: false,
      message: "target must be 'all', 'desktop', or 'phone'.",
    };
  }

  let id = fallbackId;
  if (obj.id !== undefined) {
    if (typeof obj.id !== "string" || !ID_RE.test(obj.id.trim())) {
      return {
        ok: false,
        message: "id must be 4–128 characters of [A-Za-z0-9._:-].",
      };
    }
    id = obj.id.trim();
  }

  const agent =
    typeof obj.agent === "string" ? obj.agent.trim().slice(0, 120) : "";
  const agentId =
    typeof obj.agent_id === "string" ? obj.agent_id.trim().slice(0, 128) : "";
  const computer =
    typeof obj.computer === "string" ? obj.computer.trim().slice(0, 120) : "";

  return {
    ok: true,
    data: {
      id,
      title,
      body,
      target: targetRaw,
      agent,
      agent_id: agentId,
      computer,
    },
  };
}
