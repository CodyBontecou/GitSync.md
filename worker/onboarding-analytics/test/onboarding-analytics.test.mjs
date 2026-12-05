import assert from "node:assert/strict";
import { DatabaseSync } from "node:sqlite";
import test from "node:test";

import worker from "../src/index.ts";

const installId = "00000000-0000-4000-8000-000000000001";

class FakeD1Database {
  preparedSql = "";
  statements = [];
  runValues = [];

  prepare(sql) {
    this.preparedSql = sql;
    return {
      bind: (...values) => ({
        values,
        run: async () => {
          this.runValues.push(values);
          return { success: true };
        },
      }),
    };
  }

  async batch(statements) {
    this.statements = statements;
    return statements.map(() => ({ success: true }));
  }
}

async function deleteEvents(headers = {}, env = {}) {
  const db = new FakeD1Database();
  const request = new Request("https://sync-md-onboarding-analytics.example/v1/installations/current", {
    method: "DELETE",
    headers,
  });
  const response = await worker.fetch(request, { DB: db, ...env });
  return { db, response, json: response.status === 204 ? undefined : await response.json() };
}

test("retired ingestion acknowledges old clients without storing anything", async () => {
  const db = new FakeD1Database();
  const request = new Request("https://sync-md-onboarding-analytics.example/v1/events", {
    method: "POST",
    headers: { "content-type": "application/json", authorization: "Bearer anything" },
    body: JSON.stringify({
      installId,
      events: [{ eventName: "sync_paywall_viewed", properties: { appVersion: "3.0", platform: "ios" } }],
    }),
  });

  const response = await worker.fetch(request, { DB: db });

  assert.equal(response.status, 204);
  assert.equal(request.bodyUsed, false, "the event body is never read");
  assert.equal(db.preparedSql, "");
  assert.deepEqual(db.statements, []);
  assert.deepEqual(db.runValues, []);
});

test("health reports that ingestion is retired", async () => {
  const response = await worker.fetch(new Request("https://sync-md-onboarding-analytics.example/health"), {
    DB: new FakeD1Database(),
  });
  assert.equal(response.status, 200);
  assert.deepEqual(await response.json(), { ok: true, service: "sync-md-onboarding-analytics", ingestion: "retired" });
});

test("installation deletion is token-authenticated and parameterized", async () => {
  const { db, response, json } = await deleteEvents({
    authorization: "Bearer delete-token",
    "x-installation-id": installId.toUpperCase(),
  }, { DELETION_TOKEN: "delete-token" });

  assert.equal(response.status, 204);
  assert.equal(json, undefined);
  assert.match(db.preparedSql, /^DELETE FROM onboarding_events WHERE install_id = \?$/);
  assert.deepEqual(db.runValues, [[installId]]);
});

test("installation deletion fails closed without configured token", async () => {
  const { db, response, json } = await deleteEvents({ "x-installation-id": installId });
  assert.equal(response.status, 503);
  assert.equal(json.error, "deletion_unavailable");
  assert.deepEqual(db.runValues, []);
});

test("installation deletion rejects unauthorized and malformed IDs", async () => {
  const unauthorized = await deleteEvents({
    authorization: "Bearer wrong",
    "x-installation-id": installId,
  }, { DELETION_TOKEN: "delete-token" });
  assert.equal(unauthorized.response.status, 401);
  assert.equal(unauthorized.json.error, "unauthorized");

  const malformed = await deleteEvents({
    authorization: "Bearer delete-token",
    "x-installation-id": "../../private",
  }, { DELETION_TOKEN: "delete-token" });
  assert.equal(malformed.response.status, 400);
  assert.equal(malformed.json.error, "invalid_install_id");
  assert.deepEqual(malformed.db.runValues, []);
});

test("scheduled cleanup deletes only retention-expired rows", async () => {
  const db = new FakeD1Database();
  const promises = [];
  worker.scheduled({}, { DB: db, RETENTION_DAYS: "45" }, { waitUntil: (promise) => promises.push(promise) });
  await Promise.all(promises);

  assert.match(db.preparedSql, /^\s*DELETE FROM onboarding_events WHERE datetime\(received_at\) < datetime\('now', \?\)\s*$/);
  assert.deepEqual(db.runValues, [["-45 days"]]);
});

test("cleanup normalizes RFC3339 timestamps at the exact boundary", () => {
  const db = new DatabaseSync(":memory:");
  db.exec("CREATE TABLE onboarding_events (id TEXT PRIMARY KEY, received_at TEXT NOT NULL)");
  const insert = db.prepare("INSERT INTO onboarding_events (id, received_at) VALUES (?, ?)");
  insert.run("expired", "2026-05-15T03:59:59.999Z");
  insert.run("boundary", "2026-05-15T04:00:00.000Z");
  insert.run("newer", "2026-05-15T04:00:00.001Z");

  db.prepare(
    "DELETE FROM onboarding_events WHERE datetime(received_at) < datetime(?, ?)",
  ).run("2026-08-13T04:00:00.000Z", "-90 days");

  assert.deepEqual(
    db.prepare("SELECT id FROM onboarding_events ORDER BY id").all().map((row) => row.id),
    ["boundary", "newer"],
  );
  db.close();
});

test("scheduled cleanup defaults invalid retention to 90 days", async () => {
  const db = new FakeD1Database();
  const promises = [];
  worker.scheduled({}, { DB: db, RETENTION_DAYS: "0" }, { waitUntil: (promise) => promises.push(promise) });
  await Promise.all(promises);

  assert.deepEqual(db.runValues, [["-90 days"]]);
});

