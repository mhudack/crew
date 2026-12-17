# Crew Sync Hub

Minimal Cloudflare Worker + D1 backend that syncs your versioned list of Crew computers across devices (see [`../docs/sync.md`](../docs/sync.md)).

- Never handles terminal traffic, agent names, folders, or SSH keys.
- Stores only hashed bearer tokens (SHA-256), short-lived one-time auth codes, and each account's versioned `directory_json`.
- Protects `/auth/login` with Cloudflare Access (`Cf-Access-Jwt-Assertion` verified against your team's JWKS) and uses revocable bearer tokens on `/v1/*`.

## HTTP API

| Endpoint | Auth | Description |
| --- | --- | --- |
| `GET /health` | None | Returns `200 { "ok": true }`. |
| `GET /v1/directory` | Bearer token | Returns `200 { "version": number, "computers": [...] }`. |
| `PUT /v1/directory` | Bearer token | Optimistic-concurrency update (`{ version, computers }`, max 64 KiB). Returns `200` with `version + 1` or `409 { "error": "conflict", "version", "computers" }`. |
| `GET /auth/login?redirect_uri=...&state=...` | Cloudflare Access | Verifies `Cf-Access-Jwt-Assertion` (RS256), mints a 5-minute one-time code, and redirects `302` to `crew://auth` or `http://127.0.0.1:<1024..65535>/callback`. |
| `POST /v1/auth/exchange` | One-time code | Consumes `{ "code", "label"? }` once and returns `200 { "token", "email" }`. |
| `POST /v1/auth/logout` | Bearer token | Revokes the current bearer token (`204`). |
| `PUT /v1/push/devices` | Bearer token | Registers or refreshes an iOS APNs device token (`{ platform: "ios", device_token, environment, label? }`). |
| `DELETE /v1/push/devices` | Bearer token | Unregisters an APNs device token (`{ device_token }`, `204`). |
| `POST /v1/notify` | Bearer token | Dispatches an APNs push notification (`{ id?, title, body, target?, computer?, agent?, agent_id? }`) to the account's registered phones, deduplicated for 24h by `id`. |

## Local Development

```sh
cd hub
npm install
npm run db:migrate:local
```

Mint a local bootstrap token so you can call `/v1/directory` without Cloudflare Access:

```sh
node scripts/mint-token.mjs you@example.com --label "local-dev" --execute-local
```

Start the Worker locally:

```sh
npm run dev
```

Verify against `http://127.0.0.1:8787`:

```sh
curl http://127.0.0.1:8787/health
curl -H "Authorization: Bearer <TOKEN>" http://127.0.0.1:8787/v1/directory
```

## Tests & Typecheck

```sh
npm test
npm run typecheck
```

Re-run `npm run types` (`wrangler types --strict-vars=false`) whenever you change bindings or vars in `wrangler.jsonc`.

## Deployment

1. **Create the D1 database:**

   ```sh
   npx wrangler d1 create crew-sync
   ```

   Copy the returned `database_id` into `hub/wrangler.jsonc`.

2. **Apply migrations to the remote database:**

   ```sh
   npm run db:migrate:remote
   ```

3. **Configure Cloudflare Access variables (optional if starting with a bootstrap token):**

   Set `CF_ACCESS_TEAM_DOMAIN` (e.g. `yourteam.cloudflareaccess.com`) and `CF_ACCESS_AUD` (your Access application's Audience tag) in `wrangler.jsonc` under `vars` (or via `npx wrangler secret put CF_ACCESS_AUD` if you prefer not to check it into git).

4. **Configure APNs push secrets (optional, for background iPhone push notifications):**

   Create an Apple Push Notifications service (APNs) `.p8` key in the Apple Developer portal, then set the Worker secrets:

   ```sh
   npx wrangler secret put APNS_KEY_ID    # 10-character key ID
   npx wrangler secret put APNS_TEAM_ID   # 10-character Apple Team ID (e.g. WH58B733LW)
   npx wrangler secret put APNS_KEY_P8    # Paste the full PEM contents of AuthKey_<KEY_ID>.p8
   ```

   `APNS_BUNDLE_ID` defaults to `com.hudack.crew` in `wrangler.jsonc`. If APNs secrets are omitted, `POST /v1/notify` returns `{ "ok": true, "apns_configured": false, "delivered": 0 }`.

5. **Deploy the Worker:**

   ```sh
   npm run deploy
   ```

## Cloudflare Access Setup

Attach a custom domain (e.g. `sync.example.com`) to the deployed Worker, then create two Cloudflare Access Self-Hosted Applications in **Zero Trust → Access → Applications**:

1. **Login route (`sync.example.com/auth/login`)**:
   - Policy: **Allow** your identity provider / email address(es) (Google, GitHub, email OTP, etc.).
   - Copy the application's **Audience (AUD) Tag** into `CF_ACCESS_AUD` and your team domain (`<team>.cloudflareaccess.com`) into `CF_ACCESS_TEAM_DOMAIN`, then redeploy.
2. **API routes (`sync.example.com/v1/*`)**:
   - Policy: **Bypass** (Everyone).
   - Native Crew clients authenticate directly with `Authorization: Bearer <token>` against D1 without juggling Access cookies.

*(If you only protect the exact `/auth/login` path in Access rather than the whole hostname, `/v1/*` and `/health` are already unblocked; adding an explicit Bypass app for `/v1/*` is only needed when a broader wildcard Access app covers the domain.)*

## Bootstrap Token (Before Setting Up Access)

You can mint a long-lived bearer token directly in D1 and paste it into Crew Settings right away:

```sh
# Print SQL and commands without executing:
node scripts/mint-token.mjs you@example.com --label "macbook"

# Or execute directly against remote D1:
node scripts/mint-token.mjs you@example.com --label "macbook" --execute-remote
```

Only the SHA-256 hash is stored in D1; save the printed plaintext token immediately.
