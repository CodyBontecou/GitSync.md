# Sync.md onboarding analytics Worker (retired)

GitSync.md no longer collects onboarding or paywall analytics. The app code that sent
events was removed; this Worker stays deployed only to wind the old data down.

What it does now:

- `POST /v1/events` answers `204` without reading the body or touching D1. Versions of the
  app released before the removal keep posting events, and a 2xx tells them to drop each
  one instead of retrying it.
- A daily cron (`29 3 * * *`) deletes rows older than `RETENTION_DAYS` (default 90, bounded
  1–365). With nothing new arriving, the `onboarding_events` table empties itself within
  90 days of this version's deploy.
- `DELETE /v1/installations/current` deletes the rows for the UUID in `X-Installation-ID`,
  for privacy requests until then. It needs the `DELETION_TOKEN` bearer and fails closed
  with 503 when the token is unset. The app's privacy-request email includes the
  installation ID only when an earlier version created one. Never put that ID in a public
  issue, and never paste the deletion token into email, shell history or support records.
- `GET /health` reports `"ingestion": "retired"`.

Cloudflare Worker invocation logs and D1 backups/time travel have their own lifecycles;
the cron can't delete those.

## Deploy

CI (`.github/workflows/premium-workers.yml`) tests and dry-runs this Worker but doesn't
deploy it. To deploy:

```bash
cd worker/onboarding-analytics
npm ci
npm test && npm run typecheck
npm run deploy
curl -sS https://sync-md-onboarding-analytics.costream.workers.dev/health
```

## Once the table is empty

Check with:

```bash
wrangler d1 execute sync-md-onboarding-analytics --remote --command \
"SELECT COUNT(*) AS rows, MIN(received_at) AS oldest FROM onboarding_events;"
```

When it's empty and old app versions have mostly been updated away, the Worker and its D1
database can be deleted. That is a separate, owner-approved step.
