import { validateRedirectUri, verifyAccessJwt } from "./access.js";
import { readApnsConfig, sendApnsNotification } from "./apns.js";
import { parseStoredConfig, validateConfigPayload } from "./config.js";
import { randomToken, sha256Hex } from "./crypto.js";
import {
  parseStoredDirectory,
  validateDirectoryPayload,
} from "./directory.js";
import {
  extractBearerToken,
  jsonResponse,
  MAX_AUTH_BODY_BYTES,
  MAX_CONFIG_BODY_BYTES,
  MAX_DIRECTORY_BODY_BYTES,
  MAX_NOTIFY_BODY_BYTES,
  readBoundedText,
} from "./http.js";
import {
  type ApnsEnvironment,
  validateNotifyPayload,
  validatePushDevicePayload,
  validateUnregisterDevicePayload,
} from "./push.js";

const AUTH_CODE_TTL_SECONDS = 5 * 60;
const MAX_STATE_LENGTH = 512;
const MAX_LABEL_LENGTH = 256;

export interface HandlerOptions {
  nowSeconds?: () => number;
  fetchFn?: typeof fetch;
  jwksCache?: Cache | null;
}

interface TokenAuthResult {
  email: string;
  tokenHash: string;
}

interface AccountRow {
  version: number;
  directory_json: string;
}

interface AccountConfigRow {
  config_version: number;
  config_json: string;
}

async function authenticateBearer(
  request: Request,
  env: Env,
): Promise<TokenAuthResult | null> {
  const token = extractBearerToken(request);
  if (!token) return null;

  const tokenHash = await sha256Hex(token);
  const row = await env.DB.prepare(
    "SELECT email FROM tokens WHERE token_hash = ?",
  )
    .bind(tokenHash)
    .first<{ email: string }>();

  if (!row) return null;
  return { email: row.email, tokenHash };
}

function scheduleTouchToken(
  env: Env,
  ctx: ExecutionContext,
  tokenHash: string,
  now: number,
): void {
  ctx.waitUntil(
    env.DB.prepare("UPDATE tokens SET last_used_at = ? WHERE token_hash = ?")
      .bind(now, tokenHash)
      .run()
      .catch((error: unknown) => {
        console.error(
          JSON.stringify({
            message: "failed to update token last_used_at",
            error: error instanceof Error ? error.message : String(error),
          }),
        );
      }),
  );
}

async function handleGetDirectory(
  request: Request,
  env: Env,
  ctx: ExecutionContext,
  now: number,
): Promise<Response> {
  const auth = await authenticateBearer(request, env);
  if (!auth) {
    return jsonResponse({ error: "unauthorized" }, 401);
  }

  scheduleTouchToken(env, ctx, auth.tokenHash, now);

  const account = await env.DB.prepare(
    "SELECT version, directory_json FROM accounts WHERE email = ?",
  )
    .bind(auth.email)
    .first<AccountRow>();

  if (!account) {
    return jsonResponse({ error: "unauthorized" }, 401);
  }

  return jsonResponse({
    version: account.version,
    computers: parseStoredDirectory(account.directory_json),
  });
}

async function handlePutDirectory(
  request: Request,
  env: Env,
  ctx: ExecutionContext,
  now: number,
): Promise<Response> {
  const auth = await authenticateBearer(request, env);
  if (!auth) {
    return jsonResponse({ error: "unauthorized" }, 401);
  }

  scheduleTouchToken(env, ctx, auth.tokenHash, now);

  const bodyResult = await readBoundedText(request, MAX_DIRECTORY_BODY_BYTES);
  if (!bodyResult.ok) {
    return jsonResponse({ error: "payload_too_large" }, 413);
  }

  let parsedBody: unknown;
  try {
    parsedBody = JSON.parse(bodyResult.text);
  } catch {
    return jsonResponse({ error: "invalid_json" }, 400);
  }

  const validation = validateDirectoryPayload(parsedBody);
  if (!validation.ok) {
    return jsonResponse(
      { error: "invalid_directory", message: validation.message },
      400,
    );
  }

  const { version: expectedVersion, computers } = validation.data;
  const directoryJson = JSON.stringify({ computers });

  const updateResult = await env.DB.prepare(
    "UPDATE accounts SET directory_json = ?, version = version + 1, updated_at = ? WHERE email = ? AND version = ?",
  )
    .bind(directoryJson, now, auth.email, expectedVersion)
    .run();

  if (updateResult.meta.changes === 1) {
    return jsonResponse({
      version: expectedVersion + 1,
      computers,
    });
  }

  const current = await env.DB.prepare(
    "SELECT version, directory_json FROM accounts WHERE email = ?",
  )
    .bind(auth.email)
    .first<AccountRow>();

  if (!current) {
    return jsonResponse({ error: "unauthorized" }, 401);
  }

  return jsonResponse(
    {
      error: "conflict",
      version: current.version,
      computers: parseStoredDirectory(current.directory_json),
    },
    409,
  );
}

async function handleGetConfig(
  request: Request,
  env: Env,
  ctx: ExecutionContext,
  now: number,
): Promise<Response> {
  const auth = await authenticateBearer(request, env);
  if (!auth) {
    return jsonResponse({ error: "unauthorized" }, 401);
  }

  scheduleTouchToken(env, ctx, auth.tokenHash, now);

  const account = await env.DB.prepare(
    "SELECT config_version, config_json FROM accounts WHERE email = ?",
  )
    .bind(auth.email)
    .first<AccountConfigRow>();

  if (!account) {
    return jsonResponse({ error: "unauthorized" }, 401);
  }

  return jsonResponse({
    version: account.config_version,
    config: parseStoredConfig(account.config_json),
  });
}

async function handlePutConfig(
  request: Request,
  env: Env,
  ctx: ExecutionContext,
  now: number,
): Promise<Response> {
  const auth = await authenticateBearer(request, env);
  if (!auth) {
    return jsonResponse({ error: "unauthorized" }, 401);
  }

  scheduleTouchToken(env, ctx, auth.tokenHash, now);

  const bodyResult = await readBoundedText(request, MAX_CONFIG_BODY_BYTES);
  if (!bodyResult.ok) {
    return jsonResponse({ error: "payload_too_large" }, 413);
  }

  let parsedBody: unknown;
  try {
    parsedBody = JSON.parse(bodyResult.text);
  } catch {
    return jsonResponse({ error: "invalid_json" }, 400);
  }

  const validation = validateConfigPayload(parsedBody);
  if (!validation.ok) {
    return jsonResponse(
      { error: "invalid_config", message: validation.message },
      400,
    );
  }

  const { version: expectedVersion, config } = validation.data;
  const configJson = JSON.stringify(config);

  const updateResult = await env.DB.prepare(
    "UPDATE accounts SET config_json = ?, config_version = config_version + 1, updated_at = ? WHERE email = ? AND config_version = ?",
  )
    .bind(configJson, now, auth.email, expectedVersion)
    .run();

  if (updateResult.meta.changes === 1) {
    return jsonResponse({
      version: expectedVersion + 1,
      config,
    });
  }

  const current = await env.DB.prepare(
    "SELECT config_version, config_json FROM accounts WHERE email = ?",
  )
    .bind(auth.email)
    .first<AccountConfigRow>();

  if (!current) {
    return jsonResponse({ error: "unauthorized" }, 401);
  }

  return jsonResponse(
    {
      error: "conflict",
      version: current.config_version,
      config: parseStoredConfig(current.config_json),
    },
    409,
  );
}

async function handleAuthLogin(
  request: Request,
  url: URL,
  env: Env,
  ctx: ExecutionContext,
  now: number,
  options?: HandlerOptions,
): Promise<Response> {
  const redirectUri = validateRedirectUri(url.searchParams.get("redirect_uri"));
  if (!redirectUri) {
    return jsonResponse({ error: "invalid_redirect_uri" }, 400);
  }

  const state = url.searchParams.get("state");
  if (state !== null && state.length > MAX_STATE_LENGTH) {
    return jsonResponse({ error: "invalid_state" }, 400);
  }

  const assertion = request.headers.get("Cf-Access-Jwt-Assertion");
  if (!assertion) {
    return jsonResponse({ error: "unauthorized" }, 401);
  }

  const verified = await verifyAccessJwt(assertion, env, ctx, {
    nowSeconds: now,
    fetchFn: options?.fetchFn,
    cache: options?.jwksCache,
  });
  if (!verified) {
    return jsonResponse({ error: "unauthorized" }, 401);
  }

  const { email } = verified;

  await env.DB.prepare(
    "INSERT OR IGNORE INTO accounts (email, version, directory_json, updated_at) VALUES (?, 0, '{\"computers\":[]}', ?)",
  )
    .bind(email, now)
    .run();

  const code = randomToken(32);
  const codeHash = await sha256Hex(code);
  const expiresAt = now + AUTH_CODE_TTL_SECONDS;

  await env.DB.prepare(
    "INSERT INTO auth_codes (code_hash, email, redirect_uri, expires_at) VALUES (?, ?, ?, ?)",
  )
    .bind(codeHash, email, redirectUri, expiresAt)
    .run();

  ctx.waitUntil(
    env.DB.prepare("DELETE FROM auth_codes WHERE expires_at <= ?")
      .bind(now)
      .run()
      .catch((error: unknown) => {
        console.error(
          JSON.stringify({
            message: "failed to purge expired auth codes",
            error: error instanceof Error ? error.message : String(error),
          }),
        );
      }),
  );

  const params = new URLSearchParams({ code });
  if (state !== null && state.length > 0) {
    params.set("state", state);
  }

  return new Response(null, {
    status: 302,
    headers: {
      Location: `${redirectUri}?${params.toString()}`,
      "Cache-Control": "no-store",
    },
  });
}

async function handleAuthExchange(
  request: Request,
  env: Env,
  now: number,
): Promise<Response> {
  const bodyResult = await readBoundedText(request, MAX_AUTH_BODY_BYTES);
  if (!bodyResult.ok) {
    return jsonResponse({ error: "payload_too_large" }, 413);
  }

  let parsedBody: unknown;
  try {
    parsedBody = JSON.parse(bodyResult.text);
  } catch {
    return jsonResponse({ error: "invalid_json" }, 400);
  }

  if (
    typeof parsedBody !== "object" ||
    parsedBody === null ||
    Array.isArray(parsedBody)
  ) {
    return jsonResponse({ error: "invalid_request" }, 400);
  }

  const record = parsedBody as Record<string, unknown>;
  if (typeof record.code !== "string" || record.code.trim().length === 0) {
    return jsonResponse({ error: "invalid_request" }, 400);
  }

  let label = "";
  if (record.label !== undefined) {
    if (
      typeof record.label !== "string" ||
      record.label.length > MAX_LABEL_LENGTH
    ) {
      return jsonResponse({ error: "invalid_request" }, 400);
    }
    label = record.label.trim();
  }

  const codeHash = await sha256Hex(record.code);
  const consumed = await env.DB.prepare(
    "DELETE FROM auth_codes WHERE code_hash = ? AND expires_at > ? RETURNING email",
  )
    .bind(codeHash, now)
    .first<{ email: string }>();

  if (!consumed) {
    return jsonResponse({ error: "invalid_code" }, 401);
  }

  const token = randomToken(32);
  const tokenHash = await sha256Hex(token);

  await env.DB.prepare(
    "INSERT INTO tokens (token_hash, email, label, created_at, last_used_at) VALUES (?, ?, ?, ?, NULL)",
  )
    .bind(tokenHash, consumed.email, label, now)
    .run();

  return jsonResponse({
    token,
    email: consumed.email,
  });
}

interface PushDeviceRow {
  device_token: string;
  environment: string;
}

const PUSH_DEDUPE_TTL_SECONDS = 24 * 60 * 60;

async function handlePutPushDevice(
  request: Request,
  env: Env,
  ctx: ExecutionContext,
  now: number,
): Promise<Response> {
  const auth = await authenticateBearer(request, env);
  if (!auth) {
    return jsonResponse({ error: "unauthorized" }, 401);
  }
  scheduleTouchToken(env, ctx, auth.tokenHash, now);

  const bodyResult = await readBoundedText(request, MAX_NOTIFY_BODY_BYTES);
  if (!bodyResult.ok) {
    return jsonResponse({ error: "payload_too_large" }, 413);
  }

  let parsedBody: unknown;
  try {
    parsedBody = JSON.parse(bodyResult.text);
  } catch {
    return jsonResponse({ error: "invalid_json" }, 400);
  }

  const validation = validatePushDevicePayload(parsedBody);
  if (!validation.ok) {
    return jsonResponse(
      { error: "invalid_device", message: validation.message },
      400,
    );
  }

  const { device_token, platform, environment, label } = validation.data;
  await env.DB.prepare(
    `INSERT INTO push_devices (email, device_token, platform, environment, label, updated_at)
     VALUES (?, ?, ?, ?, ?, ?)
     ON CONFLICT(email, device_token) DO UPDATE SET
       platform = excluded.platform,
       environment = excluded.environment,
       label = excluded.label,
       updated_at = excluded.updated_at`,
  )
    .bind(auth.email, device_token, platform, environment, label, now)
    .run();

  return jsonResponse({ ok: true, registered: true });
}

async function handleDeletePushDevice(
  request: Request,
  env: Env,
  ctx: ExecutionContext,
  now: number,
): Promise<Response> {
  const auth = await authenticateBearer(request, env);
  if (!auth) {
    return jsonResponse({ error: "unauthorized" }, 401);
  }
  scheduleTouchToken(env, ctx, auth.tokenHash, now);

  const bodyResult = await readBoundedText(request, MAX_NOTIFY_BODY_BYTES);
  if (!bodyResult.ok) {
    return jsonResponse({ error: "payload_too_large" }, 413);
  }

  let parsedBody: unknown;
  try {
    parsedBody = JSON.parse(bodyResult.text);
  } catch {
    return jsonResponse({ error: "invalid_json" }, 400);
  }

  const validation = validateUnregisterDevicePayload(parsedBody);
  if (!validation.ok) {
    return jsonResponse(
      { error: "invalid_device", message: validation.message },
      400,
    );
  }

  await env.DB.prepare(
    "DELETE FROM push_devices WHERE email = ? AND device_token = ?",
  )
    .bind(auth.email, validation.data.device_token)
    .run();

  return new Response(null, {
    status: 204,
    headers: { "Cache-Control": "no-store" },
  });
}

async function handlePostNotify(
  request: Request,
  env: Env,
  ctx: ExecutionContext,
  now: number,
  options?: HandlerOptions,
): Promise<Response> {
  const auth = await authenticateBearer(request, env);
  if (!auth) {
    return jsonResponse({ error: "unauthorized" }, 401);
  }
  scheduleTouchToken(env, ctx, auth.tokenHash, now);

  const bodyResult = await readBoundedText(request, MAX_NOTIFY_BODY_BYTES);
  if (!bodyResult.ok) {
    return jsonResponse({ error: "payload_too_large" }, 413);
  }

  let parsedBody: unknown;
  try {
    parsedBody = JSON.parse(bodyResult.text);
  } catch {
    return jsonResponse({ error: "invalid_json" }, 400);
  }

  const validation = validateNotifyPayload(parsedBody, randomToken(16));
  if (!validation.ok) {
    return jsonResponse(
      { error: "invalid_notification", message: validation.message },
      400,
    );
  }

  const notification = validation.data;

  // Deduplicate by notification id so desktop + crewd never double-push the phone.
  const insertResult = await env.DB.prepare(
    "INSERT OR IGNORE INTO push_notifications (id, email, created_at) VALUES (?, ?, ?)",
  )
    .bind(notification.id, auth.email, now)
    .run();

  ctx.waitUntil(
    env.DB.prepare("DELETE FROM push_notifications WHERE created_at < ?")
      .bind(now - PUSH_DEDUPE_TTL_SECONDS)
      .run()
      .catch(() => {}),
  );

  if (insertResult.meta.changes === 0) {
    return jsonResponse({
      ok: true,
      id: notification.id,
      deduplicated: true,
      sent: 0,
      failed: 0,
      pruned: 0,
    });
  }

  if (notification.target === "desktop") {
    return jsonResponse({
      ok: true,
      id: notification.id,
      sent: 0,
      failed: 0,
      pruned: 0,
      skipped: "desktop_only",
    });
  }

  const apnsConfig = readApnsConfig(env);
  if (!apnsConfig) {
    return jsonResponse({
      ok: true,
      id: notification.id,
      sent: 0,
      failed: 0,
      pruned: 0,
      apns_configured: false,
    });
  }

  const devicesResult = await env.DB.prepare(
    "SELECT device_token, environment FROM push_devices WHERE email = ? AND platform = 'ios'",
  )
    .bind(auth.email)
    .all<PushDeviceRow>();

  const devices = devicesResult.results ?? [];
  if (devices.length === 0) {
    return jsonResponse({
      ok: true,
      id: notification.id,
      sent: 0,
      failed: 0,
      pruned: 0,
      devices: 0,
    });
  }

  const fetchFn = options?.fetchFn ?? fetch;
  let sent = 0;
  let failed = 0;
  const toPrune: string[] = [];

  await Promise.all(
    devices.map(async (device) => {
      const environment: ApnsEnvironment =
        device.environment === "sandbox" ? "sandbox" : "production";
      try {
        const result = await sendApnsNotification(
          apnsConfig,
          device.device_token,
          environment,
          notification,
          now,
          fetchFn,
        );
        if (result.ok) {
          sent++;
        } else {
          failed++;
          if (result.prune) {
            toPrune.push(device.device_token);
          }
        }
      } catch {
        failed++;
      }
    }),
  );

  if (toPrune.length > 0) {
    await Promise.all(
      toPrune.map((token) =>
        env.DB.prepare(
          "DELETE FROM push_devices WHERE email = ? AND device_token = ?",
        )
          .bind(auth.email, token)
          .run(),
      ),
    );
  }

  return jsonResponse({
    ok: true,
    id: notification.id,
    sent,
    failed,
    pruned: toPrune.length,
  });
}

async function handleAuthLogout(request: Request, env: Env): Promise<Response> {
  const auth = await authenticateBearer(request, env);
  if (!auth) {
    return jsonResponse({ error: "unauthorized" }, 401);
  }

  await env.DB.prepare("DELETE FROM tokens WHERE token_hash = ?")
    .bind(auth.tokenHash)
    .run();

  return new Response(null, {
    status: 204,
    headers: { "Cache-Control": "no-store" },
  });
}

function methodNotAllowed(allowed: string): Response {
  return jsonResponse({ error: "method_not_allowed" }, 405, {
    Allow: allowed,
  });
}

export async function handleRequest(
  request: Request,
  env: Env,
  ctx: ExecutionContext,
  options?: HandlerOptions,
): Promise<Response> {
  const url = new URL(request.url);
  const now = options?.nowSeconds
    ? options.nowSeconds()
    : Math.floor(Date.now() / 1000);

  try {
    switch (url.pathname) {
      case "/health":
        if (request.method !== "GET") return methodNotAllowed("GET");
        return jsonResponse({ ok: true });

      case "/v1/directory":
        if (request.method === "GET") {
          return await handleGetDirectory(request, env, ctx, now);
        }
        if (request.method === "PUT") {
          return await handlePutDirectory(request, env, ctx, now);
        }
        return methodNotAllowed("GET, PUT");

      case "/v1/config":
        if (request.method === "GET") {
          return await handleGetConfig(request, env, ctx, now);
        }
        if (request.method === "PUT") {
          return await handlePutConfig(request, env, ctx, now);
        }
        return methodNotAllowed("GET, PUT");

      case "/auth/login":
        if (request.method !== "GET") return methodNotAllowed("GET");
        return await handleAuthLogin(request, url, env, ctx, now, options);

      case "/v1/auth/exchange":
        if (request.method !== "POST") return methodNotAllowed("POST");
        return await handleAuthExchange(request, env, now);

      case "/v1/auth/logout":
        if (request.method !== "POST") return methodNotAllowed("POST");
        return await handleAuthLogout(request, env);

      case "/v1/push/devices":
        if (request.method === "PUT") {
          return await handlePutPushDevice(request, env, ctx, now);
        }
        if (request.method === "DELETE") {
          return await handleDeletePushDevice(request, env, ctx, now);
        }
        return methodNotAllowed("PUT, DELETE");

      case "/v1/notify":
        if (request.method !== "POST") return methodNotAllowed("POST");
        return await handlePostNotify(request, env, ctx, now, options);

      default:
        return jsonResponse({ error: "not_found" }, 404);
    }
  } catch (error) {
    console.error(
      JSON.stringify({
        message: "unhandled request error",
        method: request.method,
        path: url.pathname,
        error: error instanceof Error ? error.message : String(error),
      }),
    );
    return jsonResponse({ error: "internal_error" }, 500);
  }
}

export default {
  async fetch(
    request: Request,
    env: Env,
    ctx: ExecutionContext,
  ): Promise<Response> {
    return handleRequest(request, env, ctx);
  },
} satisfies ExportedHandler<Env>;
