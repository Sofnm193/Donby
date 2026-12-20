# trakt-oauth-proxy (Cloudflare Worker)

Stateless, zero-database Trakt.tv OAuth 2.0 + PKCE (`S256`) proxy for Donby on `https://trakt.donnny.top`.

## Architecture

- Supports Trakt's new PKCE apps (`TRAKT_CLIENT_ID` only, no `client_secret` required) against `https://auth.trakt.tv`.
- Uses Cloudflare Custom Domain (`trakt.donnny.top`), which overrides the `*.donnny.top` wildcard A record without affecting other subdomains.
- Enforces per-IP rate limiting (`7 requests / 60 seconds`) on all `/oauth/*` routes via Cloudflare Workers native Rate Limiting binding (`IP_RATE_LIMITER`, zero database).
- Switching from Development to Production only requires updating `TRAKT_CLIENT_ID` in `wrangler.jsonc` and running `npx wrangler deploy` — no Donby client update needed.
- After login, Donby calls `https://api.trakt.tv` directly for all Scrobble and Sync traffic.
- `GET /oauth/start` always requests `scope=public offline_access`, so every authorization grant includes a refresh token.

## OAuth Revoke Contract

`POST /oauth/revoke` accepts a legacy single `token` field and/or the newer `refresh_token` / `access_token` fields, plus an optional `token_type_hint` (`refresh_token` or `access_token`). At least one valid, non-empty token field (512 characters or fewer) is required; any provided token field longer than 512 characters is rejected.

Revocation order, deduplicated by value:

1. `refresh_token`, if present, is revoked first with `token_type_hint=refresh_token`.
2. `access_token`, if present and distinct from `refresh_token`, is revoked second with `token_type_hint=access_token`.
3. Legacy `token`, if present and distinct from both of the above, is revoked last, forwarding a valid `token_type_hint` when the caller supplied one. Without a hint it defaults to access-token semantics, matching older clients that only ever sent an access token under `token`.

All revocations for a single call happen inside one worker request, so only one IP rate-limit hit is consumed.

- On full success: `200 { revoked: true, revoked_refresh, revoked_access }`, where each flag is true only if that token kind was actually revoked.
- On any upstream failure: the first failed upstream status (or `502`) with `{ revoked: false, revoked_refresh, revoked_access, error: "trakt_revoke_failed", upstream_errors: [...] }`. Token values are never included in the response or in logs.

This endpoint remains backward compatible with older clients that only send `{ token }`.

## Deploy

1. In Trakt Developer Portal (`https://developer.trakt.tv`), ensure your app's **Redirect URI** is:
   ```text
   https://trakt.donnny.top/oauth/callback
   ```
2. Deploy with Wrangler:
   ```sh
   cd /Users/don/git/Donby/workers/trakt-oauth-proxy
   npx wrangler login
   npx wrangler deploy
   ```
3. Verify:
   ```sh
   curl -fsS https://trakt.donnny.top/health
   # Expected: {"ok":true,"service":"donby-trakt-oauth-proxy","mode":"pkce","configured":true}
   ```
