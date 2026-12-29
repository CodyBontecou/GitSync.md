import { test } from "node:test";
import assert from "node:assert/strict";
import {
  cookieMatchesState,
  isValidState,
  stateBinding,
  STATE_COOKIE,
} from "../lib/oauthState";
import login from "../api/auth/login";
import callback from "../api/auth/callback";

function mockRes() {
  const r: any = { headers: {} as Record<string, string>, code: 200 };
  r.status = (c: number) => ((r.code = c), r);
  r.json = (b: unknown) => ((r.body = b), r);
  r.setHeader = (k: string, v: string) => ((r.headers[k] = v), r);
  r.redirect = (c: number, u: string) => ((r.code = c), (r.location = u), r);
  return r;
}

const STATE = "0123456789abcdef0123456789abcdef";

test("state validation", () => {
  assert.ok(isValidState(STATE));
  for (const bad of [undefined, "", "short", "a b".repeat(10), ["x"], "a".repeat(129)])
    assert.equal(isValidState(bad), false);
});

test("cookie must match state", () => {
  const c = `${STATE_COOKIE}=${stateBinding(STATE)}`;
  assert.ok(cookieMatchesState(`a=b; ${c}`, STATE));
  assert.equal(cookieMatchesState(c, STATE + "x"), false);
  assert.equal(cookieMatchesState(undefined, STATE), false);
});

test("login rejects missing state and sets binding cookie", () => {
  process.env.GITHUB_CLIENT_ID = "id";
  const bad = mockRes();
  login({ query: {}, headers: { host: "h" } } as any, bad);
  assert.equal(bad.code, 400);
  const ok = mockRes();
  login({ query: { state: STATE }, headers: { host: "h" } } as any, ok);
  assert.equal(ok.code, 302);
  assert.match(ok.headers["Set-Cookie"], /HttpOnly; Secure; SameSite=Lax/);
});

test("callback rejects missing state or cookie before contacting GitHub", async () => {
  process.env.GITHUB_CLIENT_ID = "id";
  process.env.GITHUB_CLIENT_SECRET = "secret";
  const orig = globalThis.fetch;
  globalThis.fetch = (() => {
    throw new Error("should not fetch");
  }) as any;
  try {
    for (const req of [
      { query: { code: "c" }, headers: {} },
      { query: { code: "c", state: STATE }, headers: {} },
      { query: { code: "c", state: STATE }, headers: { cookie: `${STATE_COOKIE}=nope` } },
    ]) {
      const res = mockRes();
      await callback(req as any, res);
      assert.equal(res.code, 400);
    }
  } finally {
    globalThis.fetch = orig;
  }
});

test("callback redirects with state when cookie matches", async () => {
  process.env.GITHUB_CLIENT_ID = "id";
  process.env.GITHUB_CLIENT_SECRET = "secret";
  const orig = globalThis.fetch;
  globalThis.fetch = (async () => ({ json: async () => ({ access_token: "tok" }) })) as any;
  try {
    const res = mockRes();
    await callback(
      {
        query: { code: "c", state: STATE },
        headers: { cookie: `${STATE_COOKIE}=${stateBinding(STATE)}` },
      } as any,
      res
    );
    assert.equal(res.code, 302);
    assert.equal(res.location, `syncmd://auth?token=tok&state=${STATE}`);
  } finally {
    globalThis.fetch = orig;
  }
});
