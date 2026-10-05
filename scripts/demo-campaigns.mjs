#!/usr/bin/env node
// Runs the seeded demo campaigns of «پوشاک نگارین» through the real workflow
// functions as the trusted demo worker (role app_worker, tenant claims, no RLS
// bypass). It uses the dated variants app.*_at because the demo story is
// anchored in the past; end users only get server-time wrappers:
//   1. winback          submit (as of its start) -> auto-approved (low risk)
//                       -> dispatch at its start -> measure as of the anchor
//   2. vip-discount     submit -> refused by the ΔNetProfit gate (GR-06)
//   3. autumn-cross-sell submit -> pending_approval, left for a HUMAN to decide
// Idempotent: every step is a no-op or a pure recomputation on re-run.
// Local databases only (same guard as the seed).
import path from 'node:path';
import { fileURLToPath } from 'node:url';
import pg from 'pg';
import { assertLocalOrOverride, databaseUrl } from './lib/db-guard.mjs';
import { buildDataset, SEED_ANCHOR } from './seed.mjs';

const DEMO_SUB = '00000000-0000-0000-0000-00000000de30';

async function asTenant(client, sellerId, fn) {
  await client.query('BEGIN');
  try {
    await client.query('SET LOCAL ROLE app_worker');
    await client.query("SELECT set_config('request.jwt.claims', $1, true)", [
      JSON.stringify({ sub: DEMO_SUB, role: 'authenticated', seller_id: sellerId }),
    ]);
    const r = await fn();
    await client.query('COMMIT');
    return r;
  } catch (e) {
    await client.query('ROLLBACK').catch(() => {});
    throw e;
  }
}

const one = async (client, sql, params) => (await client.query(sql, params)).rows[0].r;

async function main() {
  const url = databaseUrl();
  assertLocalOrOverride(url, { action: 'demo:campaigns', overrideFlag: '--allow-nonlocal' });
  const { campaigns } = buildDataset().expectations;
  const client = new pg.Client({ connectionString: url });
  await client.connect();
  try {
    const w = campaigns.winback;
    await asTenant(client, w.sellerId, async () => {
      const startDay = w.start.slice(0, 10);
      const sub = await one(client, 'SELECT app.submit_campaign_at($1, $2::date) AS r', [w.id, startDay]);
      console.log(`winback      submit   → ${sub.accepted ? sub.status : sub.reason}`);
      const dis = await one(client, 'SELECT app.dispatch_campaign_at($1, $2::timestamptz) AS r', [w.id, w.start]);
      console.log(`winback      dispatch → ${dis.dispatched ? `queued ${dis.queued}, suppressed ${dis.suppressed}, new ${dis.new_logs}` : dis.reason}`);
      const m = await one(client, 'SELECT app.measure_campaign_at($1, $2::date) AS r', [w.id, SEED_ANCHOR]);
      console.log(`winback      measure  → ${m.outcome}: ΔNetProfit ${m.delta_net_profit} (z=${m.conversion_z_score})`);
    });
    for (const key of ['vip-discount', 'autumn-cross-sell']) {
      const c = campaigns[key];
      await asTenant(client, c.sellerId, async () => {
        const r = await one(client, 'SELECT app.submit_campaign_at($1, $2::date) AS r', [c.id, SEED_ANCHOR]);
        const detail = r.accepted ? r.status : `${r.reason ?? 'refused'}${r.estimate ? ` (expected ΔNetProfit ${r.estimate.expected_delta_net_profit})` : ''}`;
        console.log(`${key.padEnd(12)} submit   → ${detail}`);
      });
    }
  } finally {
    await client.end();
  }
}

if (process.argv[1] && fileURLToPath(import.meta.url) === path.resolve(process.argv[1])) {
  main().catch((e) => {
    console.error(`❌ demo:campaigns: ${e.message}`);
    process.exit(1);
  });
}
