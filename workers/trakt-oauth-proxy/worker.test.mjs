import test from "node:test";
import assert from "node:assert/strict";
import worker from "./worker.js";

const ENV = {
  TRAKT_CLIENT_ID: "test-client-id",
  PUBLIC_BASE_URL: "https://trakt.example.test",
  CALLBACK_SCHEME: "donby://trakt/callback",
};

const STATE = "a".repeat(20);
const CODE_CHALLENGE = "b".repeat(43);
const CODE_VERIFIER = "c".repeat(43);

function makeFetchMock(responses) {
  const calls = [];
  let i = 0;
  const fn = async (url, options) => {
    const bodyParsed = options && options.body ? JSON.parse(options.body) : null;
    calls.push({ url: String(url), options, body: bodyParsed });
    const resp =
      typeof responses === "function"
        ? responses(calls.length - 1, calls[calls.length - 1])
        : responses[i++];
    const status = resp.status ?? 200;
    const ok = resp.ok ?? (status >= 200 && status < 300);
    const text = JSON.stringify(resp.body ?? {});
    return { status, ok, text: async () => text };
  };
  fn.calls = calls;
  return fn;
}

async function withMockFetch(mock, run) {
  const original = global.fetch;
  global.fetch = mock;
  try {
    await run();
  } finally {
    global.fetch = original;
  }
}

test("GET /health reports pkce mode when configured", async () => {
  const req = new Request("https://proxy.test/health");
  const res = await worker.fetch(req, ENV);
  assert.equal(res.status, 200);
  const body = await res.json();
  assert.equal(body.ok, true);
  assert.equal(body.mode, "pkce");
  assert.equal(body.configured, true);
});

test("GET /oauth/start sets scope=public offline_access and PKCE params", async () => {
  const url =
    `https://proxy.test/oauth/start?state=${STATE}` +
    `&code_challenge=${CODE_CHALLENGE}&code_challenge_method=S256`;
  const req = new Request(url);
  const res = await worker.fetch(req, ENV);
  assert.equal(res.status, 302);
  const location = new URL(res.headers.get("location"));
  assert.equal(location.hostname, "auth.trakt.tv");
  assert.equal(location.searchParams.get("scope"), "public offline_access");
  assert.equal(location.searchParams.get("client_id"), ENV.TRAKT_CLIENT_ID);
  assert.equal(location.searchParams.get("state"), STATE);
  assert.equal(location.searchParams.get("code_challenge"), CODE_CHALLENGE);
  assert.equal(location.searchParams.get("code_challenge_method"), "S256");
  assert.equal(
    location.searchParams.get("redirect_uri"),
    "https://trakt.example.test/oauth/callback"
  );
});

test("GET /oauth/callback success forwards code and state", async () => {
  const req = new Request(`https://proxy.test/oauth/callback?code=auth-code-1&state=${STATE}`);
  const res = await worker.fetch(req, ENV);
  assert.equal(res.status, 302);
  const target = new URL(res.headers.get("location"));
  assert.equal(target.protocol, "donby:");
  assert.equal(target.searchParams.get("code"), "auth-code-1");
  assert.equal(target.searchParams.get("state"), STATE);
});

test("GET /oauth/callback forwards provider error", async () => {
  const req = new Request(
    `https://proxy.test/oauth/callback?error=access_denied&error_description=nope&state=${STATE}`
  );
  const res = await worker.fetch(req, ENV);
  assert.equal(res.status, 302);
  const target = new URL(res.headers.get("location"));
  assert.equal(target.searchParams.get("error"), "access_denied");
  assert.equal(target.searchParams.get("error_description"), "nope");
  assert.equal(target.searchParams.get("code"), null);
});

test("POST /oauth/exchange success merges client_id into upstream token response", async () => {
  const mock = makeFetchMock([
    { status: 200, body: { access_token: "AT", refresh_token: "RT", token_type: "bearer", expires_in: 7200 } },
  ]);
  await withMockFetch(mock, async () => {
    const req = new Request("https://proxy.test/oauth/exchange", {
      method: "POST",
      body: JSON.stringify({ code: "auth-code-1", code_verifier: CODE_VERIFIER }),
    });
    const res = await worker.fetch(req, ENV);
    assert.equal(res.status, 200);
    const body = await res.json();
    assert.equal(body.access_token, "AT");
    assert.equal(body.client_id, ENV.TRAKT_CLIENT_ID);
    assert.equal(mock.calls.length, 1);
    assert.equal(mock.calls[0].body.grant_type, "authorization_code");
    assert.equal(mock.calls[0].body.code, "auth-code-1");
    assert.equal(mock.calls[0].body.code_verifier, CODE_VERIFIER);
    assert.equal(mock.calls[0].body.redirect_uri, "https://trakt.example.test/oauth/callback");
    assert.equal(mock.calls[0].options.headers["User-Agent"], "Donby-Trakt-OAuth-Proxy/1.2");
  });
});

test("POST /oauth/exchange passes through upstream error", async () => {
  const mock = makeFetchMock([{ status: 400, ok: false, body: { error: "invalid_grant" } }]);
  await withMockFetch(mock, async () => {
    const req = new Request("https://proxy.test/oauth/exchange", {
      method: "POST",
      body: JSON.stringify({ code: "bad-code", code_verifier: CODE_VERIFIER }),
    });
    const res = await worker.fetch(req, ENV);
    assert.equal(res.status, 400);
    const body = await res.json();
    assert.equal(body.error, "invalid_grant");
  });
});

test("POST /oauth/refresh success merges client_id", async () => {
  const mock = makeFetchMock([{ status: 200, body: { access_token: "AT2", refresh_token: "RT2" } }]);
  await withMockFetch(mock, async () => {
    const req = new Request("https://proxy.test/oauth/refresh", {
      method: "POST",
      body: JSON.stringify({ refresh_token: "RT" }),
    });
    const res = await worker.fetch(req, ENV);
    assert.equal(res.status, 200);
    const body = await res.json();
    assert.equal(body.access_token, "AT2");
    assert.equal(body.client_id, ENV.TRAKT_CLIENT_ID);
    assert.equal(mock.calls[0].body.grant_type, "refresh_token");
  });
});

test("POST /oauth/refresh passes through upstream error", async () => {
  const mock = makeFetchMock([{ status: 401, ok: false, body: { error: "invalid_grant" } }]);
  await withMockFetch(mock, async () => {
    const req = new Request("https://proxy.test/oauth/refresh", {
      method: "POST",
      body: JSON.stringify({ refresh_token: "bad" }),
    });
    const res = await worker.fetch(req, ENV);
    assert.equal(res.status, 401);
    const body = await res.json();
    assert.equal(body.error, "invalid_grant");
  });
});

test("POST /oauth/revoke legacy {token} defaults to access-token semantics", async () => {
  const mock = makeFetchMock([{ status: 200, body: {} }]);
  await withMockFetch(mock, async () => {
    const req = new Request("https://proxy.test/oauth/revoke", {
      method: "POST",
      body: JSON.stringify({ token: "legacy-at" }),
    });
    const res = await worker.fetch(req, ENV);
    assert.equal(res.status, 200);
    const body = await res.json();
    assert.deepEqual(body, { revoked: true, revoked_refresh: false, revoked_access: true });
    assert.equal(mock.calls.length, 1);
    assert.equal(mock.calls[0].body.token, "legacy-at");
    assert.equal(mock.calls[0].body.token_type_hint, undefined);
  });
});

test("POST /oauth/revoke legacy {token, token_type_hint: refresh_token}", async () => {
  const mock = makeFetchMock([{ status: 200, body: {} }]);
  await withMockFetch(mock, async () => {
    const req = new Request("https://proxy.test/oauth/revoke", {
      method: "POST",
      body: JSON.stringify({ token: "legacy-rt", token_type_hint: "refresh_token" }),
    });
    const res = await worker.fetch(req, ENV);
    const body = await res.json();
    assert.deepEqual(body, { revoked: true, revoked_refresh: true, revoked_access: false });
    assert.equal(mock.calls[0].body.token_type_hint, "refresh_token");
  });
});

test("POST /oauth/revoke dual {refresh_token, access_token} revokes refresh before access", async () => {
  const mock = makeFetchMock([
    { status: 200, body: {} },
    { status: 200, body: {} },
  ]);
  await withMockFetch(mock, async () => {
    const req = new Request("https://proxy.test/oauth/revoke", {
      method: "POST",
      body: JSON.stringify({ refresh_token: "RT1", access_token: "AT1" }),
    });
    const res = await worker.fetch(req, ENV);
    const body = await res.json();
    assert.deepEqual(body, { revoked: true, revoked_refresh: true, revoked_access: true });
    assert.equal(mock.calls.length, 2);
    assert.equal(mock.calls[0].body.token, "RT1");
    assert.equal(mock.calls[0].body.token_type_hint, "refresh_token");
    assert.equal(mock.calls[1].body.token, "AT1");
    assert.equal(mock.calls[1].body.token_type_hint, "access_token");
  });
});

test("POST /oauth/revoke dedupes identical token values across fields", async () => {
  const mock = makeFetchMock([
    { status: 200, body: {} },
    { status: 200, body: {} },
  ]);
  await withMockFetch(mock, async () => {
    const req = new Request("https://proxy.test/oauth/revoke", {
      method: "POST",
      body: JSON.stringify({ token: "RT1", refresh_token: "RT1", access_token: "AT1" }),
    });
    const res = await worker.fetch(req, ENV);
    const body = await res.json();
    assert.deepEqual(body, { revoked: true, revoked_refresh: true, revoked_access: true });
    assert.equal(mock.calls.length, 2);
  });
});

test("POST /oauth/revoke reports upstream failure without leaking token values", async () => {
  const mock = makeFetchMock([
    { status: 400, ok: false, body: { error: "invalid_grant" } },
    { status: 200, body: {} },
  ]);
  await withMockFetch(mock, async () => {
    const req = new Request("https://proxy.test/oauth/revoke", {
      method: "POST",
      body: JSON.stringify({ refresh_token: "RT-secret", access_token: "AT-secret" }),
    });
    const res = await worker.fetch(req, ENV);
    assert.equal(res.status, 400);
    const bodyText = await res.text();
    assert.ok(!bodyText.includes("RT-secret"));
    assert.ok(!bodyText.includes("AT-secret"));
    const body = JSON.parse(bodyText);
    assert.equal(body.revoked, false);
    assert.equal(body.revoked_refresh, false);
    assert.equal(body.revoked_access, true);
    assert.equal(body.error, "trakt_revoke_failed");
    assert.equal(body.upstream_errors.length, 1);
    assert.equal(body.upstream_errors[0].kind, "refresh");
  });
});

test("POST /oauth/revoke rejects when no valid token is provided", async () => {
  const req = new Request("https://proxy.test/oauth/revoke", {
    method: "POST",
    body: JSON.stringify({}),
  });
  const res = await worker.fetch(req, ENV);
  assert.equal(res.status, 400);
  const body = await res.json();
  assert.equal(body.error, "invalid_token");
});

test("POST /oauth/revoke rejects an oversized token even if another field is valid", async () => {
  const req = new Request("https://proxy.test/oauth/revoke", {
    method: "POST",
    body: JSON.stringify({ token: "x".repeat(600), refresh_token: "ok-rt" }),
  });
  const res = await worker.fetch(req, ENV);
  assert.equal(res.status, 400);
  const body = await res.json();
  assert.equal(body.error, "invalid_token");
});

test("POST /oauth/revoke rejects an oversized JSON body as 413", async () => {
  const req = new Request("https://proxy.test/oauth/revoke", {
    method: "POST",
    body: JSON.stringify({ token: "x".repeat(4990) }),
  });
  const res = await worker.fetch(req, ENV);
  assert.equal(res.status, 413);
  const body = await res.json();
  assert.equal(body.error, "payload_too_large");
});
