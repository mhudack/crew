import { execFileSync } from "node:child_process";
import path from "node:path";
import { fileURLToPath } from "node:url";
import { afterEach, beforeAll, beforeEach, describe, expect, it } from "vitest";
import { sha256Hex } from "../src/crypto.js";
import { resetApnsJwtCache } from "../src/apns.js";
import { handleRequest, type HandlerOptions } from "../src/index.js";
import {
  generateTestRsaKeyPair,
  signJwt,
  type TestRsaKeyPair,
} from "./helpers/jwt.js";
import { createTestSqliteD1, type TestSqliteD1 } from "./helpers/sqlite-d1.js";

interface TestCtx {
  ctx: ExecutionContext;
  flush(): Promise<void>;
}

function createTestExecutionContext(): TestCtx {
  const pending: Promise<unknown>[] = [];
  const ctx = {
    waitUntil(promise: Promise<unknown>) {
      pending.push(promise);
    },
    passThroughOnException() {
      throw new Error("passThroughOnException must not be called");
    },
    props: {},
  } as unknown as ExecutionContext;

  return {
    ctx,
    async flush() {
      await Promise.all(pending.splice(0));
    },
  };
}

describe("Crew Sync Hub", () => {
  let primaryKey: TestRsaKeyPair;
  let rotatedKey: TestRsaKeyPair;
  let rogueKey: TestRsaKeyPair;

  let sqlite: TestSqliteD1;
  let env: Env;
  let nowSeconds: number;

  const TEAM_DOMAIN = "crew-test.cloudflareaccess.com";
  const ACCESS_AUD = "aud-tag-1234567890abcdef";

  beforeAll(async () => {
    [primaryKey, rotatedKey, rogueKey] = await Promise.all([
      generateTestRsaKeyPair("kid-primary"),
      generateTestRsaKeyPair("kid-rotated"),
      generateTestRsaKeyPair("kid-rogue"),
    ]);
  });

  beforeEach(() => {
    sqlite = createTestSqliteD1();
    nowSeconds = 1_770_000_000;
    env = {
      DB: sqlite.d1,
      CF_ACCESS_TEAM_DOMAIN: TEAM_DOMAIN,
      CF_ACCESS_AUD: ACCESS_AUD,
    };
  });

  afterEach(() => {
    sqlite.close();
  });

  async function seedAccountAndToken(
    email: string,
    plaintextToken: string,
    label = "test-device",
  ): Promise<string> {
    const tokenHash = await sha256Hex(plaintextToken);
    sqlite.rawDb
      .prepare(
        `INSERT OR IGNORE INTO accounts (email, version, directory_json, updated_at)
         VALUES (?, 0, '{"computers":[]}', ?)`,
      )
      .run(email, nowSeconds);
    sqlite.rawDb
      .prepare(
        `INSERT INTO tokens (token_hash, email, label, created_at, last_used_at)
         VALUES (?, ?, ?, ?, NULL)`,
      )
      .run(tokenHash, email, label, nowSeconds);
    return tokenHash;
  }

  function makeJwksFetch(keys: JsonWebKey[]): {
    fetchFn: typeof fetch;
    getCallCount: () => number;
  } {
    let calls = 0;
    const fetchFn: typeof fetch = async (input) => {
      calls++;
      const url = typeof input === "string" ? input : input instanceof URL ? input.toString() : input.url;
      expect(url).toBe(`https://${TEAM_DOMAIN}/cdn-cgi/access/certs`);
      return new Response(JSON.stringify({ keys }), {
        status: 200,
        headers: { "Content-Type": "application/json" },
      });
    };
    return { fetchFn, getCallCount: () => calls };
  }

  async function call(
    request: Request,
    options?: Partial<HandlerOptions>,
    customEnv?: Env,
  ): Promise<{ response: Response; flush: () => Promise<void> }> {
    const testCtx = createTestExecutionContext();
    const response = await handleRequest(request, customEnv ?? env, testCtx.ctx, {
      nowSeconds: () => nowSeconds,
      ...options,
    });
    return { response, flush: testCtx.flush };
  }

  describe("Health & routing", () => {
    it("GET /health returns 200 { ok: true }", async () => {
      const { response } = await call(new Request("https://hub.example/health"));
      expect(response.status).toBe(200);
      expect(await response.json()).toEqual({ ok: true });
    });

    it("returns 404 for unknown routes and 405 for wrong methods", async () => {
      const { response: notFound } = await call(
        new Request("https://hub.example/unknown"),
      );
      expect(notFound.status).toBe(404);
      expect(await notFound.json()).toEqual({ error: "not_found" });

      const { response: badMethod } = await call(
        new Request("https://hub.example/health", { method: "POST" }),
      );
      expect(badMethod.status).toBe(405);
      expect(badMethod.headers.get("Allow")).toBe("GET");
    });
  });

  describe("GET /v1/directory", () => {
    it("returns 401 when Authorization header is missing, malformed, or unknown", async () => {
      const cases = [
        new Request("https://hub.example/v1/directory"),
        new Request("https://hub.example/v1/directory", {
          headers: { Authorization: "Basic dXNlcjpwYXNz" },
        }),
        new Request("https://hub.example/v1/directory", {
          headers: { Authorization: "Bearer " },
        }),
        new Request("https://hub.example/v1/directory", {
          headers: { Authorization: "Bearer nonexistent-token" },
        }),
      ];

      for (const req of cases) {
        const { response } = await call(req);
        expect(response.status).toBe(401);
        expect(await response.json()).toEqual({ error: "unauthorized" });
      }
    });

    it("returns initial empty directory and updates last_used_at via waitUntil", async () => {
      const tokenHash = await seedAccountAndToken("alice@example.com", "tok-alice-1");

      const { response, flush } = await call(
        new Request("https://hub.example/v1/directory", {
          headers: { Authorization: "Bearer tok-alice-1" },
        }),
      );

      expect(response.status).toBe(200);
      expect(response.headers.get("Cache-Control")).toBe("no-store");
      expect(await response.json()).toEqual({
        version: 0,
        computers: [],
      });

      await flush();

      const tokenRow = sqlite.rawDb
        .prepare("SELECT token_hash, last_used_at FROM tokens WHERE token_hash = ?")
        .get(tokenHash) as { token_hash: string; last_used_at: number | null };
      expect(tokenRow.last_used_at).toBe(nowSeconds);
      // Confirm plaintext token is never stored in DB.
      const plaintextCheck = sqlite.rawDb
        .prepare("SELECT token_hash FROM tokens WHERE token_hash = ?")
        .get("tok-alice-1");
      expect(plaintextCheck).toBeUndefined();
    });
  });

  describe("PUT /v1/directory", () => {
    it("increments version and preserves unknown fields on computers", async () => {
      await seedAccountAndToken("alice@example.com", "tok-alice-1");

      const computersV1 = [
        {
          id: "comp-mini",
          name: "Mini PC",
          address: "mike@mini.tail8ec48c.ts.net",
          pushEnabled: true,
          metadata: { os: "linux", orderHint: 1 },
        },
        {
          id: "comp-hetzner",
          name: "Hetzner",
          address: "dev@fulldna-devbox.tail8ec48c.ts.net:2222",
          customField: "keep-me",
        },
      ];

      const { response: putRes, flush } = await call(
        new Request("https://hub.example/v1/directory", {
          method: "PUT",
          headers: {
            Authorization: "Bearer tok-alice-1",
            "Content-Type": "application/json",
          },
          body: JSON.stringify({ version: 0, computers: computersV1 }),
        }),
      );
      await flush();

      expect(putRes.status).toBe(200);
      expect(await putRes.json()).toEqual({
        version: 1,
        computers: computersV1,
      });

      const { response: getRes } = await call(
        new Request("https://hub.example/v1/directory", {
          headers: { Authorization: "Bearer tok-alice-1" },
        }),
      );
      expect(getRes.status).toBe(200);
      expect(await getRes.json()).toEqual({
        version: 1,
        computers: computersV1,
      });
    });

    it("rejects invalid payloads, duplicate IDs, and bodies > 64 KiB", async () => {
      await seedAccountAndToken("alice@example.com", "tok-alice-1");

      const invalidPayloads: Array<{ body: string; expectedStatus: number }> = [
        { body: "not-json{", expectedStatus: 400 },
        { body: JSON.stringify([]), expectedStatus: 400 },
        { body: JSON.stringify({ version: -1, computers: [] }), expectedStatus: 400 },
        { body: JSON.stringify({ version: 1.5, computers: [] }), expectedStatus: 400 },
        { body: JSON.stringify({ version: "0", computers: [] }), expectedStatus: 400 },
        { body: JSON.stringify({ version: 0, computers: {} }), expectedStatus: 400 },
        {
          body: JSON.stringify({
            version: 0,
            computers: [{ id: "", name: "A", address: "u@h" }],
          }),
          expectedStatus: 400,
        },
        {
          body: JSON.stringify({
            version: 0,
            computers: [{ id: "1", name: 123, address: "u@h" }],
          }),
          expectedStatus: 400,
        },
        {
          body: JSON.stringify({
            version: 0,
            computers: [{ id: "1", name: "A", address: "   " }],
          }),
          expectedStatus: 400,
        },
        {
          body: JSON.stringify({
            version: 0,
            computers: [
              { id: "dup", name: "A", address: "u@a" },
              { id: "dup", name: "B", address: "u@b" },
            ],
          }),
          expectedStatus: 400,
        },
      ];

      for (const tc of invalidPayloads) {
        const { response } = await call(
          new Request("https://hub.example/v1/directory", {
            method: "PUT",
            headers: {
              Authorization: "Bearer tok-alice-1",
              "Content-Type": "application/json",
            },
            body: tc.body,
          }),
        );
        expect(response.status).toBe(tc.expectedStatus);
      }

      // > 64 KiB body rejected even without Content-Length header (streaming cap)
      const hugePayload = JSON.stringify({
        version: 0,
        computers: [{ id: "big", name: "x".repeat(70 * 1024), address: "u@h" }],
      });
      const stream = new ReadableStream<Uint8Array>({
        start(controller) {
          controller.enqueue(new TextEncoder().encode(hugePayload));
          controller.close();
        },
      });
      const hugeReq = new Request("https://hub.example/v1/directory", {
        method: "PUT",
        headers: {
          Authorization: "Bearer tok-alice-1",
          "Content-Type": "application/json",
        },
        body: stream,
        duplex: "half",
      } as RequestInit);

      const { response: hugeRes } = await call(hugeReq);
      expect(hugeRes.status).toBe(413);
      expect(await hugeRes.json()).toEqual({ error: "payload_too_large" });
    });

    it("returns 409 Conflict with current directory on stale version without clobbering", async () => {
      await seedAccountAndToken("alice@example.com", "tok-alice-1");

      const firstList = [{ id: "c1", name: "Mac", address: "alice@mac.ts.net" }];
      const { response: r1 } = await call(
        new Request("https://hub.example/v1/directory", {
          method: "PUT",
          headers: { Authorization: "Bearer tok-alice-1" },
          body: JSON.stringify({ version: 0, computers: firstList }),
        }),
      );
      expect(r1.status).toBe(200);

      // Stale client still sends version 0
      const staleList = [{ id: "c2", name: "Stale", address: "alice@stale.ts.net" }];
      const { response: conflictRes } = await call(
        new Request("https://hub.example/v1/directory", {
          method: "PUT",
          headers: { Authorization: "Bearer tok-alice-1" },
          body: JSON.stringify({ version: 0, computers: staleList }),
        }),
      );
      expect(conflictRes.status).toBe(409);
      expect(await conflictRes.json()).toEqual({
        error: "conflict",
        version: 1,
        computers: firstList,
      });

      // Verify stored directory was NOT clobbered
      const { response: getRes } = await call(
        new Request("https://hub.example/v1/directory", {
          headers: { Authorization: "Bearer tok-alice-1" },
        }),
      );
      expect(await getRes.json()).toEqual({
        version: 1,
        computers: firstList,
      });
    });

    it("handles concurrent-style competing writes atomically so exactly one wins", async () => {
      await seedAccountAndToken("alice@example.com", "tok-device-a", "mac");
      await seedAccountAndToken("alice@example.com", "tok-device-b", "iphone");

      const listA = [{ id: "a", name: "From A", address: "a@host" }];
      const listB = [{ id: "b", name: "From B", address: "b@host" }];

      const [resA, resB] = await Promise.all([
        call(
          new Request("https://hub.example/v1/directory", {
            method: "PUT",
            headers: { Authorization: "Bearer tok-device-a" },
            body: JSON.stringify({ version: 0, computers: listA }),
          }),
        ),
        call(
          new Request("https://hub.example/v1/directory", {
            method: "PUT",
            headers: { Authorization: "Bearer tok-device-b" },
            body: JSON.stringify({ version: 0, computers: listB }),
          }),
        ),
      ]);

      const statuses = [resA.response.status, resB.response.status].sort();
      expect(statuses).toEqual([200, 409]);

      const winner = resA.response.status === 200 ? resA.response : resB.response;
      const loser = resA.response.status === 409 ? resA.response : resB.response;
      const winnerBody = (await winner.json()) as {
        version: number;
        computers: unknown[];
      };
      const loserBody = (await loser.json()) as {
        error: string;
        version: number;
        computers: unknown[];
      };

      expect(winnerBody.version).toBe(1);
      expect(loserBody.error).toBe("conflict");
      expect(loserBody.version).toBe(1);
      expect(loserBody.computers).toEqual(winnerBody.computers);
    });

    it("isolates directories between accounts", async () => {
      await seedAccountAndToken("alice@example.com", "tok-alice");
      await seedAccountAndToken("bob@example.com", "tok-bob");

      await call(
        new Request("https://hub.example/v1/directory", {
          method: "PUT",
          headers: { Authorization: "Bearer tok-alice" },
          body: JSON.stringify({
            version: 0,
            computers: [{ id: "alice-box", name: "Alice", address: "a@box" }],
          }),
        }),
      );

      const { response: bobGet } = await call(
        new Request("https://hub.example/v1/directory", {
          headers: { Authorization: "Bearer tok-bob" },
        }),
      );
      expect(bobGet.status).toBe(200);
      expect(await bobGet.json()).toEqual({ version: 0, computers: [] });
    });
  });

  describe("GET /auth/login", () => {
    it("rejects disallowed or malformed redirect_uri values with 400", async () => {
      const badRedirects = [
        null,
        "",
        "https://evil.example/callback",
        "crew://evil",
        "crew://auth/extra",
        "crew://auth?injected=1",
        "http://localhost:8080/callback",
        "http://127.0.0.1:80/callback",
        "http://127.0.0.1:1023/callback",
        "http://127.0.0.1:65536/callback",
        "http://127.0.0.1:08080/callback",
        "http://user:pass@127.0.0.1:8080/callback",
        "http://127.0.0.1:8080/callback/../other",
        "http://127.0.0.1:8080/other",
        "http://127.0.0.1:8080/callback?x=1",
        "http://127.0.0.1:8080/callback#frag",
        "https://127.0.0.1:8080/callback",
      ];

      for (const uri of badRedirects) {
        const url = new URL("https://hub.example/auth/login");
        if (uri !== null) url.searchParams.set("redirect_uri", uri);
        const { response } = await call(new Request(url));
        expect(response.status, `expected 400 for ${String(uri)}`).toBe(400);
      }
    });

    it("rejects missing config, missing JWT, bad alg, expired, future nbf, wrong aud, wrong iss, and bad signature with 401", async () => {
      const jwks = makeJwksFetch([primaryKey.publicJwk]);

      // Missing CF Access env vars
      const validJwt = await signJwt(
        { alg: "RS256", kid: primaryKey.kid, typ: "JWT" },
        {
          aud: [ACCESS_AUD],
          email: "alice@example.com",
          iss: `https://${TEAM_DOMAIN}`,
          exp: nowSeconds + 300,
          nbf: nowSeconds - 10,
        },
        primaryKey.privateKey,
      );

      const { response: unconfigured } = await call(
        new Request("https://hub.example/auth/login?redirect_uri=crew://auth", {
          headers: { "Cf-Access-Jwt-Assertion": validJwt },
        }),
        { fetchFn: jwks.fetchFn },
        { DB: sqlite.d1, CF_ACCESS_TEAM_DOMAIN: "", CF_ACCESS_AUD: "" },
      );
      expect(unconfigured.status).toBe(401);

      // Missing header
      const { response: noHeader } = await call(
        new Request("https://hub.example/auth/login?redirect_uri=crew://auth"),
        { fetchFn: jwks.fetchFn },
      );
      expect(noHeader.status).toBe(401);

      // Expired JWT
      const expiredJwt = await signJwt(
        { alg: "RS256", kid: primaryKey.kid },
        {
          aud: [ACCESS_AUD],
          email: "alice@example.com",
          iss: `https://${TEAM_DOMAIN}`,
          exp: nowSeconds - 1,
        },
        primaryKey.privateKey,
      );

      // Not-before in future
      const futureNbfJwt = await signJwt(
        { alg: "RS256", kid: primaryKey.kid },
        {
          aud: [ACCESS_AUD],
          email: "alice@example.com",
          iss: `https://${TEAM_DOMAIN}`,
          exp: nowSeconds + 300,
          nbf: nowSeconds + 60,
        },
        primaryKey.privateKey,
      );

      // Wrong audience
      const wrongAudJwt = await signJwt(
        { alg: "RS256", kid: primaryKey.kid },
        {
          aud: ["wrong-aud"],
          email: "alice@example.com",
          iss: `https://${TEAM_DOMAIN}`,
          exp: nowSeconds + 300,
        },
        primaryKey.privateKey,
      );

      // Wrong issuer
      const wrongIssJwt = await signJwt(
        { alg: "RS256", kid: primaryKey.kid },
        {
          aud: [ACCESS_AUD],
          email: "alice@example.com",
          iss: "https://other.cloudflareaccess.com",
          exp: nowSeconds + 300,
        },
        primaryKey.privateKey,
      );

      // Disallowed algorithm
      const noneAlgJwt = await signJwt(
        { alg: "none", kid: primaryKey.kid },
        {
          aud: [ACCESS_AUD],
          email: "alice@example.com",
          exp: nowSeconds + 300,
        },
        primaryKey.privateKey,
      );

      // Missing email
      const noEmailJwt = await signJwt(
        { alg: "RS256", kid: primaryKey.kid },
        {
          aud: [ACCESS_AUD],
          exp: nowSeconds + 300,
        },
        primaryKey.privateKey,
      );

      // Signed with rogue key claiming primary kid
      const wrongKeyJwt = await signJwt(
        { alg: "RS256", kid: primaryKey.kid },
        {
          aud: [ACCESS_AUD],
          email: "alice@example.com",
          iss: `https://${TEAM_DOMAIN}`,
          exp: nowSeconds + 300,
        },
        rogueKey.privateKey,
      );

      // Tampered payload
      const parts = validJwt.split(".");
      const tamperedJwt = `${parts[0]}.${Buffer.from(
        JSON.stringify({
          aud: [ACCESS_AUD],
          email: "admin@example.com",
          iss: `https://${TEAM_DOMAIN}`,
          exp: nowSeconds + 300,
        }),
      ).toString("base64url")}.${parts[2]}`;

      for (const badJwt of [
        "not-a-jwt",
        expiredJwt,
        futureNbfJwt,
        wrongAudJwt,
        wrongIssJwt,
        noneAlgJwt,
        noEmailJwt,
        wrongKeyJwt,
        tamperedJwt,
      ]) {
        const { response } = await call(
          new Request("https://hub.example/auth/login?redirect_uri=crew://auth", {
            headers: { "Cf-Access-Jwt-Assertion": badJwt },
          }),
          { fetchFn: jwks.fetchFn },
        );
        expect(response.status).toBe(401);
      }
    });

    it("verifies real RS256 JWT and redirects with code and state for crew://auth and loopback", async () => {
      const jwks = makeJwksFetch([primaryKey.publicJwk, rotatedKey.publicJwk]);
      const jwt = await signJwt(
        { alg: "RS256", kid: rotatedKey.kid, typ: "JWT" },
        {
          aud: [ACCESS_AUD],
          email: "Alice@Example.com",
          iss: `https://${TEAM_DOMAIN}`,
          exp: nowSeconds + 300,
          nbf: nowSeconds - 5,
        },
        rotatedKey.privateKey,
      );

      // 1. crew://auth with state
      const { response: res1, flush: flush1 } = await call(
        new Request(
          "https://hub.example/auth/login?redirect_uri=crew%3A%2F%2Fauth&state=xyz-state",
          { headers: { "Cf-Access-Jwt-Assertion": jwt } },
        ),
        { fetchFn: jwks.fetchFn },
      );
      await flush1();

      expect(res1.status).toBe(302);
      const loc1 = res1.headers.get("Location");
      expect(loc1).not.toBeNull();
      const parsed1 = new URL(loc1!);
      expect(`${parsed1.protocol}//${parsed1.host}`).toBe("crew://auth");
      expect(parsed1.searchParams.get("state")).toBe("xyz-state");
      const code1 = parsed1.searchParams.get("code");
      expect(code1).toBeTruthy();

      // Confirm only hashed code is stored in auth_codes
      const plaintextRow = sqlite.rawDb
        .prepare("SELECT code_hash FROM auth_codes WHERE code_hash = ?")
        .get(code1!);
      expect(plaintextRow).toBeUndefined();

      const hashedRow = sqlite.rawDb
        .prepare("SELECT email, redirect_uri, expires_at FROM auth_codes WHERE code_hash = ?")
        .get(await sha256Hex(code1!)) as {
        email: string;
        redirect_uri: string;
        expires_at: number;
      };
      expect(hashedRow).toEqual({
        email: "alice@example.com",
        redirect_uri: "crew://auth",
        expires_at: nowSeconds + 300,
      });

      // 2. loopback http://127.0.0.1:43210/callback without state
      const { response: res2, flush: flush2 } = await call(
        new Request(
          "https://hub.example/auth/login?redirect_uri=http%3A%2F%2F127.0.0.1%3A43210%2Fcallback",
          { headers: { "Cf-Access-Jwt-Assertion": jwt } },
        ),
        { fetchFn: jwks.fetchFn },
      );
      await flush2();

      expect(res2.status).toBe(302);
      const loc2 = new URL(res2.headers.get("Location")!);
      expect(loc2.origin).toBe("http://127.0.0.1:43210");
      expect(loc2.pathname).toBe("/callback");
      expect(loc2.searchParams.get("code")).toBeTruthy();
      expect(loc2.searchParams.has("state")).toBe(false);
    });

    it("caches JWKS across logins and refetches once on key rotation", async () => {
      const store = new Map<string, string>();
      const mockCache = {
        async match(req: Request) {
          const cached = store.get(req.url);
          if (!cached) return undefined;
          return new Response(cached, {
            status: 200,
            headers: { "Content-Type": "application/json" },
          });
        },
        async put(req: Request, res: Response) {
          store.set(req.url, await res.text());
        },
        async delete(req: Request) {
          return store.delete(req.url);
        },
      } as unknown as Cache;

      let activeKeys: JsonWebKey[] = [primaryKey.publicJwk];
      let fetchCalls = 0;
      const fetchFn: typeof fetch = async () => {
        fetchCalls++;
        return new Response(JSON.stringify({ keys: activeKeys }), {
          status: 200,
          headers: { "Content-Type": "application/json" },
        });
      };

      const jwtPrimary = await signJwt(
        { alg: "RS256", kid: primaryKey.kid },
        {
          aud: [ACCESS_AUD],
          email: "alice@example.com",
          iss: `https://${TEAM_DOMAIN}`,
          exp: nowSeconds + 300,
        },
        primaryKey.privateKey,
      );

      // First request populates cache
      const r1 = await call(
        new Request("https://hub.example/auth/login?redirect_uri=crew://auth", {
          headers: { "Cf-Access-Jwt-Assertion": jwtPrimary },
        }),
        { fetchFn, jwksCache: mockCache },
      );
      await r1.flush();
      expect(r1.response.status).toBe(302);
      expect(fetchCalls).toBe(1);

      // Second request hits cache without fetching
      const r2 = await call(
        new Request("https://hub.example/auth/login?redirect_uri=crew://auth", {
          headers: { "Cf-Access-Jwt-Assertion": jwtPrimary },
        }),
        { fetchFn, jwksCache: mockCache },
      );
      await r2.flush();
      expect(r2.response.status).toBe(302);
      expect(fetchCalls).toBe(1);

      // Rotate keys on Access; incoming JWT has new kid not yet in cache
      activeKeys = [primaryKey.publicJwk, rotatedKey.publicJwk];
      const jwtRotated = await signJwt(
        { alg: "RS256", kid: rotatedKey.kid },
        {
          aud: [ACCESS_AUD],
          email: "alice@example.com",
          iss: `https://${TEAM_DOMAIN}`,
          exp: nowSeconds + 300,
        },
        rotatedKey.privateKey,
      );

      const r3 = await call(
        new Request("https://hub.example/auth/login?redirect_uri=crew://auth", {
          headers: { "Cf-Access-Jwt-Assertion": jwtRotated },
        }),
        { fetchFn, jwksCache: mockCache },
      );
      await r3.flush();
      expect(r3.response.status).toBe(302);
      expect(fetchCalls).toBe(2);
    });
  });

  describe("POST /v1/auth/exchange & POST /v1/auth/logout", () => {
    it("exchanges code once, rejects replay, works on /v1/directory, and revokes on logout", async () => {
      const jwks = makeJwksFetch([primaryKey.publicJwk]);
      const jwt = await signJwt(
        { alg: "RS256", kid: primaryKey.kid },
        {
          aud: [ACCESS_AUD],
          email: "mike@example.com",
          iss: `https://${TEAM_DOMAIN}`,
          exp: nowSeconds + 300,
        },
        primaryKey.privateKey,
      );

      // Login
      const { response: loginRes, flush: loginFlush } = await call(
        new Request(
          "https://hub.example/auth/login?redirect_uri=http%3A%2F%2F127.0.0.1%3A12345%2Fcallback&state=s1",
          { headers: { "Cf-Access-Jwt-Assertion": jwt } },
        ),
        { fetchFn: jwks.fetchFn },
      );
      await loginFlush();
      expect(loginRes.status).toBe(302);
      const code = new URL(loginRes.headers.get("Location")!).searchParams.get(
        "code",
      )!;

      // Exchange valid code
      const { response: exchangeRes } = await call(
        new Request("https://hub.example/v1/auth/exchange", {
          method: "POST",
          headers: { "Content-Type": "application/json" },
          body: JSON.stringify({ code, label: "MacBook Pro" }),
        }),
      );
      expect(exchangeRes.status).toBe(200);
      const exchangeBody = (await exchangeRes.json()) as {
        token: string;
        email: string;
      };
      expect(exchangeBody.email).toBe("mike@example.com");
      expect(exchangeBody.token.length).toBeGreaterThanOrEqual(40);

      // Replay same code must fail
      const { response: replayRes } = await call(
        new Request("https://hub.example/v1/auth/exchange", {
          method: "POST",
          headers: { "Content-Type": "application/json" },
          body: JSON.stringify({ code }),
        }),
      );
      expect(replayRes.status).toBe(401);
      expect(await replayRes.json()).toEqual({ error: "invalid_code" });

      // Use bearer token on GET & PUT /v1/directory
      const { response: getRes, flush: getFlush } = await call(
        new Request("https://hub.example/v1/directory", {
          headers: { Authorization: `Bearer ${exchangeBody.token}` },
        }),
      );
      await getFlush();
      expect(getRes.status).toBe(200);
      expect(await getRes.json()).toEqual({ version: 0, computers: [] });

      const { response: putRes, flush: putFlush } = await call(
        new Request("https://hub.example/v1/directory", {
          method: "PUT",
          headers: { Authorization: `Bearer ${exchangeBody.token}` },
          body: JSON.stringify({
            version: 0,
            computers: [{ id: "mbp", name: "MacBook", address: "mike@mbp.ts.net" }],
          }),
        }),
      );
      await putFlush();
      expect(putRes.status).toBe(200);
      expect((await putRes.json()) as { version: number }).toMatchObject({
        version: 1,
      });

      // Logout revokes token
      const { response: logoutRes } = await call(
        new Request("https://hub.example/v1/auth/logout", {
          method: "POST",
          headers: { Authorization: `Bearer ${exchangeBody.token}` },
        }),
      );
      expect(logoutRes.status).toBe(204);

      // Subsequent GET with revoked token returns 401
      const { response: afterLogout } = await call(
        new Request("https://hub.example/v1/directory", {
          headers: { Authorization: `Bearer ${exchangeBody.token}` },
        }),
      );
      expect(afterLogout.status).toBe(401);
      expect(await afterLogout.json()).toEqual({ error: "unauthorized" });

      // Logout with already-revoked token returns 401
      const { response: secondLogout } = await call(
        new Request("https://hub.example/v1/auth/logout", {
          method: "POST",
          headers: { Authorization: `Bearer ${exchangeBody.token}` },
        }),
      );
      expect(secondLogout.status).toBe(401);
    });

    it("rejects expired auth codes", async () => {
      const jwks = makeJwksFetch([primaryKey.publicJwk]);
      const jwt = await signJwt(
        { alg: "RS256", kid: primaryKey.kid },
        {
          aud: [ACCESS_AUD],
          email: "mike@example.com",
          iss: `https://${TEAM_DOMAIN}`,
          exp: nowSeconds + 600,
        },
        primaryKey.privateKey,
      );

      const { response: loginRes, flush } = await call(
        new Request("https://hub.example/auth/login?redirect_uri=crew://auth", {
          headers: { "Cf-Access-Jwt-Assertion": jwt },
        }),
        { fetchFn: jwks.fetchFn },
      );
      await flush();
      const code = new URL(loginRes.headers.get("Location")!).searchParams.get(
        "code",
      )!;

      // Advance clock past the 5-minute TTL
      nowSeconds += 301;

      const { response: exchangeRes } = await call(
        new Request("https://hub.example/v1/auth/exchange", {
          method: "POST",
          headers: { "Content-Type": "application/json" },
          body: JSON.stringify({ code }),
        }),
      );
      expect(exchangeRes.status).toBe(401);
      expect(await exchangeRes.json()).toEqual({ error: "invalid_code" });
    });

    it("rejects malformed exchange payloads with 400", async () => {
      for (const body of [
        "bad-json",
        JSON.stringify({}),
        JSON.stringify({ code: "" }),
        JSON.stringify({ code: "abc", label: 123 }),
      ]) {
        const { response } = await call(
          new Request("https://hub.example/v1/auth/exchange", {
            method: "POST",
            body,
          }),
        );
        expect(response.status).toBe(400);
      }
    });
  });

  describe("GET & PUT /v1/config", () => {
    it("reads, updates, preserves unknown keys, and enforces optimistic concurrency", async () => {
      const token = "cfg-token-1";
      await seedAccountAndToken("cfg@example.com", token);

      const { response: initialRes, flush: f1 } = await call(
        new Request("https://hub.example/v1/config", {
          headers: { Authorization: `Bearer ${token}` },
        }),
      );
      await f1();
      expect(initialRes.status).toBe(200);
      expect(await initialRes.json()).toEqual({
        version: 0,
        config: { desktop: {}, ios: {} },
      });

      const { response: putRes, flush: f2 } = await call(
        new Request("https://hub.example/v1/config", {
          method: "PUT",
          headers: { Authorization: `Bearer ${token}` },
          body: JSON.stringify({
            version: 0,
            config: {
              desktop: { display: { fontSize: 16 }, voice: { voice: "Kore", bargeIn: true }, custom: 42 },
              ios: { display: { fontSize: 15 }, voice: { voice: "Leda", language: "da-DK" } },
            },
          }),
        }),
      );
      await f2();
      expect(putRes.status).toBe(200);
      const putJson = (await putRes.json()) as { version: number; config: Record<string, unknown> };
      expect(putJson.version).toBe(1);
      expect(putJson.config).toEqual({
        desktop: { display: { fontSize: 16 }, voice: { voice: "Kore", bargeIn: true }, custom: 42 },
        ios: { display: { fontSize: 15 }, voice: { voice: "Leda", language: "da-DK" } },
      });

      // Stale version returns 409 Conflict with current server config
      const { response: conflictRes, flush: f3 } = await call(
        new Request("https://hub.example/v1/config", {
          method: "PUT",
          headers: { Authorization: `Bearer ${token}` },
          body: JSON.stringify({
            version: 0,
            config: { desktop: {}, ios: { display: { fontSize: 10 } } },
          }),
        }),
      );
      await f3();
      expect(conflictRes.status).toBe(409);
      expect(await conflictRes.json()).toEqual({
        error: "conflict",
        version: 1,
        config: putJson.config,
      });

      // Invalid payloads return 400; missing auth returns 401
      const { response: badRes, flush: f4 } = await call(
        new Request("https://hub.example/v1/config", {
          method: "PUT",
          headers: { Authorization: `Bearer ${token}` },
          body: JSON.stringify({ version: 1, config: { desktop: "nope", ios: {} } }),
        }),
      );
      await f4();
      expect(badRes.status).toBe(400);

      const { response: unauthRes } = await call(
        new Request("https://hub.example/v1/config"),
      );
      expect(unauthRes.status).toBe(401);
    });
  });

  describe("scripts/mint-token.mjs", () => {
    it("generates valid SQL and a working bearer token", async () => {
      const scriptPath = path.resolve(
        path.dirname(fileURLToPath(import.meta.url)),
        "../scripts/mint-token.mjs",
      );
      const output = execFileSync(
        process.execPath,
        [scriptPath, "Bootstrap@Example.com", "--label", "O'Brien's Mac"],
        { encoding: "utf8" },
      );

      const tokenMatch = /^Token:\s+(\S+)$/m.exec(output);
      const sqlMatch = /^SQL:\n(.+)$/m.exec(output);
      expect(tokenMatch).not.toBeNull();
      expect(sqlMatch).not.toBeNull();

      sqlite.rawDb.exec(sqlMatch![1]!);

      const { response, flush } = await call(
        new Request("https://hub.example/v1/directory", {
          headers: { Authorization: `Bearer ${tokenMatch![1]!}` },
        }),
      );
      await flush();

      expect(response.status).toBe(200);
      expect(await response.json()).toEqual({ version: 0, computers: [] });
    });
  });

  describe("Push notifications (/v1/push/devices and /v1/notify)", () => {
    async function generateApnsTestKeyPem(): Promise<{
      pem: string;
      publicKey: CryptoKey;
    }> {
      const pair = await crypto.subtle.generateKey(
        { name: "ECDSA", namedCurve: "P-256" },
        true,
        ["sign", "verify"],
      );
      const pkcs8 = new Uint8Array(
        await crypto.subtle.exportKey("pkcs8", pair.privateKey),
      );
      const b64 = Buffer.from(pkcs8).toString("base64");
      const lines = b64.match(/.{1,64}/g)?.join("\n") ?? b64;
      const pem = `-----BEGIN PRIVATE KEY-----\n${lines}\n-----END PRIVATE KEY-----`;
      return { pem, publicKey: pair.publicKey };
    }

    it("registers, deduplicates, delivers via APNs ES256, and prunes stale 410 tokens", async () => {
      resetApnsJwtCache();
      await seedAccountAndToken("mike@example.com", "push-token-1");
      const { pem, publicKey } = await generateApnsTestKeyPem();
      env.APNS_KEY_P8 = pem;
      env.APNS_KEY_ID = "KEY1234567";
      env.APNS_TEAM_ID = "TEAM123456";
      env.APNS_BUNDLE_ID = "com.hudack.crew";

      const goodToken = "a".repeat(64);
      const staleToken = "b".repeat(64);

      // Register two devices (production + sandbox)
      for (const [token, environment, label] of [
        [goodToken, "production", "iPhone"],
        [staleToken, "sandbox", "Old iPhone"],
      ] as const) {
        const { response, flush } = await call(
          new Request("https://hub.example/v1/push/devices", {
            method: "PUT",
            headers: {
              Authorization: "Bearer push-token-1",
              "Content-Type": "application/json",
            },
            body: JSON.stringify({
              device_token: token,
              platform: "ios",
              environment,
              label,
            }),
          }),
        );
        await flush();
        expect(response.status).toBe(200);
      }

      const apnsCalls: Array<{
        url: string;
        headers: Headers;
        body: Record<string, unknown>;
      }> = [];
      const mockApnsFetch: typeof fetch = async (input, init) => {
        const url = typeof input === "string" ? input : input.toString();
        const headers = new Headers(init?.headers);
        const body = JSON.parse(String(init?.body ?? "{}")) as Record<
          string,
          unknown
        >;
        apnsCalls.push({ url, headers, body });
        if (url.includes(staleToken)) {
          return new Response(JSON.stringify({ reason: "Unregistered" }), {
            status: 410,
          });
        }
        return new Response(null, { status: 200 });
      };

      const { response: notifyRes, flush: notifyFlush } = await call(
        new Request("https://hub.example/v1/notify", {
          method: "POST",
          headers: {
            Authorization: "Bearer push-token-1",
            "Content-Type": "application/json",
          },
          body: JSON.stringify({
            id: "notif-abc-1234",
            title: "Build finished",
            body: "All 479 tests passed.",
            target: "all",
            agent: "FullDNA",
            computer: "hetzner",
          }),
        }),
        { fetchFn: mockApnsFetch },
      );
      await notifyFlush();

      expect(notifyRes.status).toBe(200);
      expect(await notifyRes.json()).toEqual({
        ok: true,
        id: "notif-abc-1234",
        sent: 1,
        failed: 1,
        pruned: 1,
      });
      expect(apnsCalls).toHaveLength(2);
      expect(
        apnsCalls.some(
          (c) => c.url === `https://api.push.apple.com/3/device/${goodToken}`,
        ),
      ).toBe(true);
      expect(
        apnsCalls.some(
          (c) =>
            c.url ===
            `https://api.sandbox.push.apple.com/3/device/${staleToken}`,
        ),
      ).toBe(true);

      // Verify the ES256 JWT signature on the APNs request
      const authHeader = apnsCalls[0]!.headers.get("authorization") ?? "";
      expect(authHeader.startsWith("bearer ")).toBe(true);
      const jwtParts = authHeader.slice("bearer ".length).split(".");
      expect(jwtParts).toHaveLength(3);
      const sigBytes = Buffer.from(jwtParts[2]!, "base64url");
      const validSig = await crypto.subtle.verify(
        { name: "ECDSA", hash: "SHA-256" },
        publicKey,
        sigBytes,
        new TextEncoder().encode(`${jwtParts[0]}.${jwtParts[1]}`),
      );
      expect(validSig).toBe(true);

      // Stale token was pruned from D1; good token stays
      const remaining = sqlite.rawDb
        .prepare("SELECT device_token FROM push_devices WHERE email = ?")
        .all("mike@example.com") as Array<{ device_token: string }>;
      expect(remaining.map((r) => r.device_token)).toEqual([goodToken]);

      // Repeating the same notification id deduplicates without hitting APNs again
      const { response: dupRes, flush: dupFlush } = await call(
        new Request("https://hub.example/v1/notify", {
          method: "POST",
          headers: {
            Authorization: "Bearer push-token-1",
            "Content-Type": "application/json",
          },
          body: JSON.stringify({
            id: "notif-abc-1234",
            title: "Build finished",
            body: "All 479 tests passed.",
            target: "phone",
          }),
        }),
        { fetchFn: mockApnsFetch },
      );
      await dupFlush();
      expect(dupRes.status).toBe(200);
      expect(await dupRes.json()).toEqual({
        ok: true,
        id: "notif-abc-1234",
        deduplicated: true,
        sent: 0,
        failed: 0,
        pruned: 0,
      });
      expect(apnsCalls).toHaveLength(2);

      // Desktop-only notification skips APNs
      const { response: deskRes, flush: deskFlush } = await call(
        new Request("https://hub.example/v1/notify", {
          method: "POST",
          headers: {
            Authorization: "Bearer push-token-1",
            "Content-Type": "application/json",
          },
          body: JSON.stringify({
            id: "notif-desktop-only",
            body: "Desktop ping",
            target: "desktop",
          }),
        }),
        { fetchFn: mockApnsFetch },
      );
      await deskFlush();
      expect(deskRes.status).toBe(200);
      expect(await deskRes.json()).toEqual({
        ok: true,
        id: "notif-desktop-only",
        sent: 0,
        failed: 0,
        pruned: 0,
        skipped: "desktop_only",
      });
      expect(apnsCalls).toHaveLength(2);

      // DELETE unregisters the remaining device
      const { response: delRes, flush: delFlush } = await call(
        new Request("https://hub.example/v1/push/devices", {
          method: "DELETE",
          headers: {
            Authorization: "Bearer push-token-1",
            "Content-Type": "application/json",
          },
          body: JSON.stringify({ device_token: goodToken }),
        }),
      );
      await delFlush();
      expect(delRes.status).toBe(204);
      const afterDel = sqlite.rawDb
        .prepare("SELECT device_token FROM push_devices WHERE email = ?")
        .all("mike@example.com");
      expect(afterDel).toEqual([]);
    });

    it("handles missing APNs secrets gracefully without failing", async () => {
      await seedAccountAndToken("mike@example.com", "push-token-2");
      const { response, flush } = await call(
        new Request("https://hub.example/v1/notify", {
          method: "POST",
          headers: {
            Authorization: "Bearer push-token-2",
            "Content-Type": "application/json",
          },
          body: JSON.stringify({
            id: "notif-no-apns",
            body: "Tests finished",
            target: "phone",
          }),
        }),
      );
      await flush();
      expect(response.status).toBe(200);
      expect(await response.json()).toEqual({
        ok: true,
        id: "notif-no-apns",
        sent: 0,
        failed: 0,
        pruned: 0,
        apns_configured: false,
      });
    });
  });
});
