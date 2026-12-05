// GitSync.md no longer sends onboarding or paywall analytics. Versions released
// before the removal still post events here, so this Worker answers them with
// 204 without reading or storing anything: a 2xx tells those clients to drop
// the event instead of retrying it.
//
// What stays: the daily cron that deletes events past the retention window, so
// the rows collected before the removal expire on their own, and the
// token-authenticated per-installation deletion endpoint for privacy requests.

export interface Env {
  DB: D1Database;
  DELETION_TOKEN?: string;
  RETENTION_DAYS?: string;
}

const DEFAULT_RETENTION_DAYS = 90;
const INSTALL_ID_RE = /^[0-9a-f]{8}-[0-9a-f]{4}-[1-5][0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$/i;

export default {
  async fetch(request: Request, env: Env): Promise<Response> {
    const pathname = normalizedPathname(new URL(request.url).pathname);

    if (request.method === "OPTIONS") {
      return new Response(null, { status: 204, headers: corsHeaders() });
    }

    if (request.method === "GET" && pathname === "/health") {
      return json({ ok: true, service: "sync-md-onboarding-analytics", ingestion: "retired" });
    }

    if (request.method === "POST" && pathname === "/v1/events") {
      // Retired: acknowledge without reading the body, so nothing is stored.
      return new Response(null, { status: 204, headers: corsHeaders() });
    }

    if (request.method === "DELETE" && pathname === "/v1/installations/current") {
      return deleteInstallationEvents(request, env);
    }

    return json({ ok: false, error: "not_found" }, 404);
  },

  async scheduled(_controller: ScheduledController, env: Env, ctx: ExecutionContext): Promise<void> {
    ctx.waitUntil(cleanupExpiredEvents(env));
  },
};

async function deleteInstallationEvents(request: Request, env: Env): Promise<Response> {
  const authError = authorizeDeletion(request, env);
  if (authError) return authError;

  const installId = validateInstallIDHeader(request.headers.get("x-installation-id"));
  if (!installId) return json({ ok: false, error: "invalid_install_id" }, 400);

  await env.DB.prepare("DELETE FROM onboarding_events WHERE install_id = ?")
    .bind(installId)
    .run();
  return new Response(null, { status: 204, headers: corsHeaders() });
}

function authorizeDeletion(request: Request, env: Env): Response | undefined {
  if (!env.DELETION_TOKEN) return json({ ok: false, error: "deletion_unavailable" }, 503);

  const expected = `Bearer ${env.DELETION_TOKEN}`;
  if (request.headers.get("authorization") === expected) return undefined;

  return json({ ok: false, error: "unauthorized" }, 401);
}

function validateInstallIDHeader(value: string | null): string | undefined {
  return value && INSTALL_ID_RE.test(value) ? value.toLowerCase() : undefined;
}

function retentionDays(env: Env): number {
  const parsed = Number(env.RETENTION_DAYS ?? DEFAULT_RETENTION_DAYS);
  return Number.isInteger(parsed) && parsed >= 1 && parsed <= 365 ? parsed : DEFAULT_RETENTION_DAYS;
}

async function cleanupExpiredEvents(env: Env): Promise<void> {
  await env.DB.prepare(
    "DELETE FROM onboarding_events WHERE datetime(received_at) < datetime('now', ?)",
  ).bind(`-${retentionDays(env)} days`).run();
}

function json(body: unknown, status = 200): Response {
  return Response.json(body, { status, headers: corsHeaders() });
}

function normalizedPathname(pathname: string): string {
  const normalized = pathname.replace(/\/+$/, "");
  return normalized.length > 0 ? normalized : "/";
}

function corsHeaders(): HeadersInit {
  return {
    "access-control-allow-origin": "*",
    "access-control-allow-methods": "DELETE,GET,POST,OPTIONS",
    "access-control-allow-headers": "authorization,content-type,x-installation-id",
    "cache-control": "no-store",
  };
}
