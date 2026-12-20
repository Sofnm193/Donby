/**
 * trakt-oauth-proxy (Cloudflare Worker)
 *
 * Stateless, zero-database OAuth 2.0 + PKCE (S256) proxy for Donby <-> Trakt.tv.
 * Supports Trakt's new PKCE apps (client_id only, no client_secret) via auth.trakt.tv,
 * and optionally attaches TRAKT_CLIENT_SECRET if configured for legacy confidential apps.
 *
 * Config:
 *   - TRAKT_CLIENT_ID (required; var or secret)
 *   - TRAKT_CLIENT_SECRET (optional secret; omit for PKCE apps)
 *   - PUBLIC_BASE_URL (default: "https://trakt.donnny.top")
 *   - CALLBACK_SCHEME (default: "donby://trakt/callback")
 *
 * Bindings:
 *   - IP_RATE_LIMITER (Cloudflare Workers Rate Limiting API, 7 req / 60s / IP)
 */

const TRAKT_AUTH_BASE = "https://auth.trakt.tv";
const MAX_BODY_BYTES = 4096;
const STATE_PATTERN = /^[A-Za-z0-9._~-]{16,128}$/;
const PKCE_PATTERN = /^[A-Za-z0-9._~-]{43,128}$/;

const NO_STORE_HEADERS = {
  "Cache-Control": "no-store, no-cache, must-revalidate",
  "Pragma": "no-cache",
  "X-Content-Type-Options": "nosniff",
  "Referrer-Policy": "no-referrer",
};

function jsonResponse(payload, status = 200, extraHeaders = {}) {
  return new Response(JSON.stringify(payload), {
    status,
    headers: {
      "Content-Type": "application/json; charset=utf-8",
      ...NO_STORE_HEADERS,
      ...extraHeaders,
    },
  });
}

function redirectResponse(location, status = 302) {
  return new Response(null, {
    status,
    headers: {
      Location: location,
      ...NO_STORE_HEADERS,
    },
  });
}

function getPublicBaseURL(env, request) {
  const configured = (env.PUBLIC_BASE_URL || "").trim().replace(/\/+$/, "");
  if (configured) return configured;
  const reqUrl = new URL(request.url);
  return `${reqUrl.protocol}//${reqUrl.host}`;
}

function getCallbackScheme(env) {
  const configured = (env.CALLBACK_SCHEME || "").trim();
  return configured || "donby://trakt/callback";
}

function getAppConfig(env) {
  const clientId = (env.TRAKT_CLIENT_ID || "").trim();
  if (!clientId) {
    return null;
  }
  const clientSecret = (env.TRAKT_CLIENT_SECRET || "").trim();
  return { clientId, clientSecret };
}

async function readBoundedJSON(request) {
  const contentLength = Number(request.headers.get("content-length") || "0");
  if (Number.isFinite(contentLength) && contentLength > MAX_BODY_BYTES) {
    return { error: "payload_too_large", status: 413 };
  }
  const text = await request.text();
  if (text.length > MAX_BODY_BYTES) {
    return { error: "payload_too_large", status: 413 };
  }
  try {
    const parsed = JSON.parse(text);
    if (!parsed || typeof parsed !== "object" || Array.isArray(parsed)) {
      return { error: "invalid_json", status: 400 };
    }
    return { data: parsed };
  } catch {
    return { error: "invalid_json", status: 400 };
  }
}

async function callTraktOAuth(path, clientId, payload) {
  const upstream = await fetch(`${TRAKT_AUTH_BASE}${path}`, {
    method: "POST",
    headers: {
      "Content-Type": "application/json",
      "Accept": "application/json",
      "trakt-api-version": "2",
      "trakt-api-key": clientId,
      "User-Agent": "Donby-Trakt-OAuth-Proxy/1.2",
    },
    body: JSON.stringify(payload),
  });

  const text = await upstream.text();
  let parsed = null;
  if (text) {
    try {
      parsed = JSON.parse(text);
    } catch {
      parsed = null;
    }
  }
  return { status: upstream.status, ok: upstream.ok, data: parsed, rawText: text };
}

function logRequest({ route, method, status, durationMs, rateLimited = false }) {
  console.log(
    JSON.stringify({
      event: "trakt_oauth_proxy",
      route,
      method,
      status,
      duration_ms: durationMs,
      rate_limited: rateLimited,
    })
  );
}

async function checkRateLimit(request, env) {
  if (!env.IP_RATE_LIMITER || typeof env.IP_RATE_LIMITER.limit !== "function") {
    return { allowed: true };
  }
  const clientIp =
    request.headers.get("CF-Connecting-IP") ||
    request.headers.get("X-Forwarded-For")?.split(",")[0]?.trim() ||
    "unknown";
  const { success } = await env.IP_RATE_LIMITER.limit({ key: `ip:${clientIp}` });
  return { allowed: Boolean(success) };
}

export default {
  async fetch(request, env) {
    const startedAt = Date.now();
    const url = new URL(request.url);
    const { pathname } = url;
    const method = request.method.toUpperCase();

    const finish = (response, rateLimited = false) => {
      logRequest({
        route: pathname,
        method,
        status: response.status,
        durationMs: Date.now() - startedAt,
        rateLimited,
      });
      return response;
    };

    const appConfig = getAppConfig(env);

    if (pathname === "/health" && (method === "GET" || method === "HEAD")) {
      return finish(
        jsonResponse({
          ok: true,
          service: "donby-trakt-oauth-proxy",
          mode: appConfig?.clientSecret ? "confidential" : "pkce",
          configured: Boolean(appConfig),
        })
      );
    }

    // Apply per-IP rate limit (7 req / 60s) on all OAuth routes.
    if (pathname.startsWith("/oauth/")) {
      const rate = await checkRateLimit(request, env);
      if (!rate.allowed) {
        return finish(
          jsonResponse(
            {
              error: "rate_limit_exceeded",
              error_description: "Too many requests from this IP. Retry after 60 seconds.",
            },
            429,
            { "Retry-After": "60" }
          ),
          true
        );
      }
    }

    if (!appConfig && pathname.startsWith("/oauth/")) {
      return finish(
        jsonResponse(
          {
            error: "server_not_configured",
            error_description: "Missing TRAKT_CLIENT_ID.",
          },
          503
        )
      );
    }

    const publicBaseURL = getPublicBaseURL(env, request);
    const redirectUri = `${publicBaseURL}/oauth/callback`;
    const callbackScheme = getCallbackScheme(env);

    // 1. GET /oauth/start?state=...&code_challenge=...&code_challenge_method=S256
    if (pathname === "/oauth/start" && method === "GET") {
      const state = (url.searchParams.get("state") || "").trim();
      const codeChallenge = (url.searchParams.get("code_challenge") || "").trim();
      const codeChallengeMethod = (url.searchParams.get("code_challenge_method") || "S256").trim();

      if (!STATE_PATTERN.test(state)) {
        return finish(
          jsonResponse(
            {
              error: "invalid_state",
              error_description: "Query parameter 'state' must be 16-128 URL-safe characters.",
            },
            400
          )
        );
      }

      if (!appConfig.clientSecret) {
        if (!PKCE_PATTERN.test(codeChallenge) || codeChallengeMethod !== "S256") {
          return finish(
            jsonResponse(
              {
                error: "invalid_pkce",
                error_description: "Valid S256 'code_challenge' is required for PKCE OAuth.",
              },
              400
            )
          );
        }
      }

      const authURL = new URL(`${TRAKT_AUTH_BASE}/oauth/authorize`);
      authURL.searchParams.set("response_type", "code");
      authURL.searchParams.set("client_id", appConfig.clientId);
      authURL.searchParams.set("redirect_uri", redirectUri);
      authURL.searchParams.set("state", state);
      authURL.searchParams.set("scope", "public offline_access");
      if (codeChallenge) {
        authURL.searchParams.set("code_challenge", codeChallenge);
        authURL.searchParams.set("code_challenge_method", "S256");
      }
      return finish(redirectResponse(authURL.toString(), 302));
    }

    // 2. GET /oauth/callback?code=...&state=... (or ?error=...)
    if (pathname === "/oauth/callback" && method === "GET") {
      const state = (url.searchParams.get("state") || "").trim();
      const code = (url.searchParams.get("code") || "").trim();
      const error = (url.searchParams.get("error") || "").trim();
      const errorDescription = (url.searchParams.get("error_description") || "").trim();

      const target = new URL(callbackScheme);
      if (state) target.searchParams.set("state", state);

      if (error) {
        target.searchParams.set("error", error);
        if (errorDescription) {
          target.searchParams.set("error_description", errorDescription);
        }
        return finish(redirectResponse(target.toString(), 302));
      }

      if (!code || !STATE_PATTERN.test(state)) {
        target.searchParams.set("error", "invalid_callback");
        target.searchParams.set("error_description", "Missing authorization code or valid state.");
        return finish(redirectResponse(target.toString(), 302));
      }

      target.searchParams.set("code", code);
      return finish(redirectResponse(target.toString(), 302));
    }

    // 3. POST /oauth/exchange { code, code_verifier }
    if (pathname === "/oauth/exchange" && method === "POST") {
      const parsed = await readBoundedJSON(request);
      if (parsed.error) {
        return finish(jsonResponse({ error: parsed.error }, parsed.status));
      }
      const code = typeof parsed.data.code === "string" ? parsed.data.code.trim() : "";
      const codeVerifier =
        typeof parsed.data.code_verifier === "string"
          ? parsed.data.code_verifier.trim()
          : "";

      if (!code || code.length > 512) {
        return finish(jsonResponse({ error: "invalid_code" }, 400));
      }
      if (!appConfig.clientSecret && !PKCE_PATTERN.test(codeVerifier)) {
        return finish(jsonResponse({ error: "invalid_code_verifier" }, 400));
      }

      const payload = {
        code,
        client_id: appConfig.clientId,
        redirect_uri: redirectUri,
        grant_type: "authorization_code",
      };
      if (codeVerifier) {
        payload.code_verifier = codeVerifier;
      }
      if (appConfig.clientSecret) {
        payload.client_secret = appConfig.clientSecret;
      }

      const upstream = await callTraktOAuth("/oauth/token", appConfig.clientId, payload);

      if (!upstream.ok || !upstream.data) {
        return finish(
          jsonResponse(
            upstream.data || { error: "trakt_exchange_failed" },
            upstream.status || 502
          )
        );
      }

      return finish(
        jsonResponse(
          {
            ...upstream.data,
            client_id: appConfig.clientId,
          },
          200
        )
      );
    }

    // 4. POST /oauth/refresh { refresh_token }
    if (pathname === "/oauth/refresh" && method === "POST") {
      const parsed = await readBoundedJSON(request);
      if (parsed.error) {
        return finish(jsonResponse({ error: parsed.error }, parsed.status));
      }
      const refreshToken =
        typeof parsed.data.refresh_token === "string"
          ? parsed.data.refresh_token.trim()
          : "";
      if (!refreshToken || refreshToken.length > 512) {
        return finish(jsonResponse({ error: "invalid_refresh_token" }, 400));
      }

      const payload = {
        refresh_token: refreshToken,
        client_id: appConfig.clientId,
        redirect_uri: redirectUri,
        grant_type: "refresh_token",
      };
      if (appConfig.clientSecret) {
        payload.client_secret = appConfig.clientSecret;
      }

      const upstream = await callTraktOAuth("/oauth/token", appConfig.clientId, payload);

      if (!upstream.ok || !upstream.data) {
        return finish(
          jsonResponse(
            upstream.data || { error: "trakt_refresh_failed" },
            upstream.status || 502
          )
        );
      }

      return finish(
        jsonResponse(
          {
            ...upstream.data,
            client_id: appConfig.clientId,
          },
          200
        )
      );
    }

    // 5. POST /oauth/revoke { token?, refresh_token?, access_token?, token_type_hint? }
    // Backward compatible with legacy callers that send only { token }.
    if (pathname === "/oauth/revoke" && method === "POST") {
      const parsed = await readBoundedJSON(request);
      if (parsed.error) {
        return finish(jsonResponse({ error: parsed.error }, parsed.status));
      }

      const REVOKE_FIELDS = ["token", "refresh_token", "access_token"];
      const values = {};
      let anyValid = false;
      let anyTooLong = false;
      for (const field of REVOKE_FIELDS) {
        const raw = parsed.data[field];
        if (typeof raw !== "string") continue;
        const trimmed = raw.trim();
        if (!trimmed) continue;
        if (trimmed.length > 512) {
          anyTooLong = true;
          continue;
        }
        values[field] = trimmed;
        anyValid = true;
      }
      if (anyTooLong || !anyValid) {
        return finish(jsonResponse({ error: "invalid_token" }, 400));
      }

      let tokenTypeHint =
        typeof parsed.data.token_type_hint === "string"
          ? parsed.data.token_type_hint.trim()
          : "";
      if (tokenTypeHint !== "refresh_token" && tokenTypeHint !== "access_token") {
        tokenTypeHint = "";
      }

      // Ordered, deduplicated revocation plan: refresh_token first, then
      // access_token (if distinct), then legacy token (if distinct from both).
      const plan = [];
      const included = new Set();

      if (values.refresh_token) {
        plan.push({ kind: "refresh", value: values.refresh_token, hint: "refresh_token" });
        included.add(values.refresh_token);
      }
      if (values.access_token && !included.has(values.access_token)) {
        plan.push({ kind: "access", value: values.access_token, hint: "access_token" });
        included.add(values.access_token);
      }
      if (values.token && !included.has(values.token)) {
        // Legacy single-token callers default to access-token semantics unless
        // they supplied a valid token_type_hint themselves.
        const legacyKind = tokenTypeHint === "refresh_token" ? "refresh" : "access";
        plan.push({ kind: legacyKind, value: values.token, hint: tokenTypeHint || undefined });
        included.add(values.token);
      }

      let revokedRefresh = false;
      let revokedAccess = false;
      const upstreamErrors = [];
      let firstFailedStatus = 0;

      for (const item of plan) {
        const payload = {
          token: item.value,
          client_id: appConfig.clientId,
        };
        if (item.hint) {
          payload.token_type_hint = item.hint;
        }
        if (appConfig.clientSecret) {
          payload.client_secret = appConfig.clientSecret;
        }

        const upstream = await callTraktOAuth("/oauth/revoke", appConfig.clientId, payload);

        if (upstream.ok) {
          if (item.kind === "refresh") revokedRefresh = true;
          if (item.kind === "access") revokedAccess = true;
        } else {
          if (!firstFailedStatus) firstFailedStatus = upstream.status || 502;
          upstreamErrors.push({
            kind: item.kind,
            status: upstream.status || 502,
            error: (upstream.data && upstream.data.error) || "trakt_revoke_failed",
          });
        }
      }

      if (upstreamErrors.length === 0) {
        return finish(
          jsonResponse(
            { revoked: true, revoked_refresh: revokedRefresh, revoked_access: revokedAccess },
            200
          )
        );
      }

      return finish(
        jsonResponse(
          {
            revoked: false,
            revoked_refresh: revokedRefresh,
            revoked_access: revokedAccess,
            error: "trakt_revoke_failed",
            upstream_errors: upstreamErrors,
          },
          firstFailedStatus || 502
        )
      );
    }

    return finish(jsonResponse({ error: "not_found" }, 404));
  },
};
