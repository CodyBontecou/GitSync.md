import { createHash, timingSafeEqual } from "node:crypto";

// The apps generate a random `state` per sign-in. The server only accepts a
// well-formed value and binds it to the browser that started the sign-in with a
// short-lived cookie, so a callback can't be completed by a different browser.

export const STATE_COOKIE = "syncmd_oauth_state";
export const STATE_MAX_AGE_SECONDS = 600;

export function isValidState(value: unknown): value is string {
  return typeof value === "string" && /^[A-Za-z0-9_-]{16,128}$/.test(value);
}

export function stateBinding(state: string): string {
  return createHash("sha256").update(state).digest("hex");
}

export function stateCookie(state: string): string {
  return `${STATE_COOKIE}=${stateBinding(state)}; Max-Age=${STATE_MAX_AGE_SECONDS}; Path=/api/auth; HttpOnly; Secure; SameSite=Lax`;
}

export function clearStateCookie(): string {
  return `${STATE_COOKIE}=; Max-Age=0; Path=/api/auth; HttpOnly; Secure; SameSite=Lax`;
}

export function cookieMatchesState(
  cookieHeader: string | undefined,
  state: string
): boolean {
  if (!cookieHeader) return false;
  const expected = Buffer.from(stateBinding(state));
  for (const part of cookieHeader.split(";")) {
    const [name, ...rest] = part.trim().split("=");
    if (name !== STATE_COOKIE) continue;
    const actual = Buffer.from(rest.join("="));
    if (actual.length === expected.length && timingSafeEqual(actual, expected)) {
      return true;
    }
  }
  return false;
}
