import { beforeAll, describe, expect, it, vi } from "vitest";
import { FcmSender, type FcmNotification, fcmConfigurationIsPresent } from "./fcm";

let privateKey: string;
let publicKey: CryptoKey;
beforeAll(async () => {
  const pair = await crypto.subtle.generateKey({ name: "RSASSA-PKCS1-v1_5", modulusLength: 2048,
    publicExponent: new Uint8Array([1, 0, 1]), hash: "SHA-256" }, true, ["sign", "verify"]);
  if (!("privateKey" in pair)) throw new Error("Expected key pair");
  publicKey = pair.publicKey;
  const der = await crypto.subtle.exportKey("pkcs8", pair.privateKey);
  if (!(der instanceof ArrayBuffer)) throw new Error("Expected PKCS8");
  let binary = ""; for (const byte of new Uint8Array(der)) binary += String.fromCharCode(byte);
  privateKey = `-----BEGIN PRIVATE KEY-----\n${btoa(binary)}\n-----END PRIVATE KEY-----`;
});
const config = () => JSON.stringify({ project_id: "gitsync-android-test", client_email: "push@gitsync-android-test.iam.gserviceaccount.com", private_key: privateKey });
const notification = (): FcmNotification => ({ token: "synthetic_FCM-token:" + "a".repeat(120), environment: "development",
  collapseId: "a".repeat(64), title: "acme/notes", body: "New commits", repo: "acme/notes", branch: "notes/東京", hint: "hint-123", head: "b".repeat(40) });
const authorized = () => new Response(JSON.stringify({ access_token: "synthetic-OAuth-access-token", token_type: "Bearer", expires_in: 3600 }));
const accepted = () => new Response(JSON.stringify({ name: "projects/gitsync-android-test/messages/example" }));

describe("FCM HTTP v1 transport", () => {
  it("signs a correctly scoped service-account JWT and sends data-only package-bound Android hints", async () => {
    const fetcher = vi.fn<typeof fetch>().mockResolvedValueOnce(authorized()).mockResolvedValueOnce(accepted());
    expect(await new FcmSender(config(), fetcher).send(notification())).toEqual({ ok: true, status: 200, unregistered: false });
    const [oauthURL, oauth] = fetcher.mock.calls[0];
    expect(oauthURL).toBe("https://oauth2.googleapis.com/token"); expect(oauth?.redirect).toBe("error");
    const jwt = new URLSearchParams(String(oauth?.body)).get("assertion")!;
    const [header, claims, signature] = jwt.split(".");
    const decode = (text: string) => Uint8Array.from(atob(text.replace(/-/g, "+").replace(/_/g, "/")), c => c.charCodeAt(0));
    const payload = JSON.parse(new TextDecoder().decode(decode(claims)));
    expect(payload.iss).toBe("push@gitsync-android-test.iam.gserviceaccount.com");
    expect(payload.scope).toBe("https://www.googleapis.com/auth/firebase.messaging");
    expect(payload.aud).toBe("https://oauth2.googleapis.com/token"); expect(payload.exp - payload.iat).toBe(3600);
    expect(await crypto.subtle.verify("RSASSA-PKCS1-v1_5", publicKey, decode(signature), new TextEncoder().encode(`${header}.${claims}`))).toBe(true);
    const [url, request] = fetcher.mock.calls[1];
    expect(url).toBe("https://fcm.googleapis.com/v1/projects/gitsync-android-test/messages:send");
    expect(request?.headers).toMatchObject({ authorization: "Bearer synthetic-OAuth-access-token" });
    const sent = JSON.parse(String(request?.body)).message;
    expect(sent.notification).toBeUndefined();
    expect(sent.android).toMatchObject({ priority: "HIGH", ttl: "3600s" });
    expect(sent.android.restricted_package_name).toBeUndefined();
    expect(sent.data).toMatchObject({ type: "gitsync.push.v1", repo: "acme/notes", branch: "notes/東京", hint: "hint-123" });
  });
  it("shares exactly one OAuth exchange within one delivery fan-out", async () => {
    const fetcher = vi.fn<typeof fetch>().mockImplementation(async url => String(url).endsWith("/token") ? authorized() : accepted());
    const sender = new FcmSender(config(), fetcher);
    await Promise.all([sender.send({ ...notification(), androidPackage: "com.bontecou.syncmd.debug" }),
      sender.send({ ...notification(), environment: "production", androidPackage: "com.bontecou.syncmd" })]);
    expect(fetcher.mock.calls.filter(([url]) => String(url).endsWith("/token"))).toHaveLength(1);
    const payloads = fetcher.mock.calls.filter(([url]) => String(url).endsWith("messages:send")).map(([, request]) => JSON.parse(String(request?.body)));
    expect(payloads.map(x => x.message.android.restricted_package_name).sort()).toEqual(["com.bontecou.syncmd", "com.bontecou.syncmd.debug"]);
  });
  it("restricts delivery to the registered package in both environments, and leaves legacy registrations unrestricted", async () => {
    const restricted = async (environment: "development" | "production", androidPackage?: string) => {
      const fetcher = vi.fn<typeof fetch>().mockResolvedValueOnce(authorized()).mockResolvedValueOnce(accepted());
      await new FcmSender(config(), fetcher).send({ ...notification(), environment, ...(androidPackage ? { androidPackage } : {}) });
      return JSON.parse(String(fetcher.mock.calls[1][1]?.body)).message.android.restricted_package_name;
    };
    expect(await restricted("production", "com.bontecou.syncmd")).toBe("com.bontecou.syncmd");
    expect(await restricted("production", "md.gitsync.md")).toBe("md.gitsync.md");
    expect(await restricted("development", "com.bontecou.syncmd.debug")).toBe("com.bontecou.syncmd.debug");
    expect(await restricted("development", "md.gitsync.md.debug")).toBe("md.gitsync.md.debug");
    expect(await restricted("production")).toBeUndefined();
    expect(await restricted("development")).toBeUndefined();
    for (const [environment, name] of [["production", "com.bontecou.syncmd.debug"], ["development", "com.bontecou.syncmd"], ["production", "com.evil.app"]] as const) {
      const fetcher = vi.fn<typeof fetch>();
      await expect(new FcmSender(config(), fetcher).send({ ...notification(), environment, androidPackage: name })).rejects.toThrow("FcmNotificationInvalid");
      expect(fetcher).not.toHaveBeenCalled();
    }
  });
  it("prunes only a typed UNREGISTERED device, preserving registrations on credentials/configuration failures", async () => {
    for (const [status, code, prune] of [[404, "UNREGISTERED", true], [403, "SENDER_ID_MISMATCH", false], [400, "INVALID_ARGUMENT", false], [503, "UNAVAILABLE", false]] as const) {
      const fetcher = vi.fn<typeof fetch>().mockResolvedValueOnce(authorized()).mockResolvedValueOnce(new Response(JSON.stringify({ error: { details: [
        { "@type": "type.googleapis.com/google.firebase.fcm.v1.FcmError", errorCode: code },
      ] } }), { status }));
      expect((await new FcmSender(config(), fetcher).send(notification())).unregistered).toBe(prune);
    }
  });
  it("rejects missing config, invalid tokens and unbounded/invalid acknowledgements without echoing provider data", async () => {
    expect(fcmConfigurationIsPresent(undefined)).toBe(false); expect(fcmConfigurationIsPresent(config())).toBe(true);
    const empty = vi.fn<typeof fetch>();
    await expect(new FcmSender(undefined, empty).send(notification())).rejects.toThrow("FcmNotConfigured");
    await expect(new FcmSender(config(), empty).send({ ...notification(), token: "invalid token" })).rejects.toThrow("FcmNotificationInvalid");
    expect(empty).not.toHaveBeenCalled();
    const huge = vi.fn<typeof fetch>().mockResolvedValueOnce(authorized()).mockResolvedValueOnce(new Response("x".repeat(17000)));
    await expect(new FcmSender(config(), huge).send(notification())).rejects.toThrow("FcmResponseTooLarge");
    const wrong = vi.fn<typeof fetch>().mockResolvedValueOnce(authorized()).mockResolvedValueOnce(new Response(JSON.stringify({ name: "projects/another/messages/id" })));
    await expect(new FcmSender(config(), wrong).send(notification())).rejects.toThrow("FcmAcknowledgementInvalid");
  });
});
