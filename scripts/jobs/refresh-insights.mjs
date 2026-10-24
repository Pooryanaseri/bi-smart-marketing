#!/usr/bin/env node
// Nightly job: the insight cycle (migration 0112): data → analysis → insight → decision → value.
// Every analysis that can call for an action is read; a candidate that passes its data gates (0113) becomes an insight
// with its evidence and the rest are counted with why (never shown as an analysis); what is safe
// runs now (a losing kind of action switched off, this week's purchase list); price, markdown, reorder and credit
// decisions wait for the owner (GR-07); done actions are measured once they can be.
//
//   node scripts/jobs/refresh-insights.mjs [--as-of=YYYY-MM-DD]
//
// Each seller in its own transaction as app_worker with that seller's claim. Idempotent (GR-04): one open insight per
// action and subject, one key per day. An analysis that fails is reported (exit 1) without stopping the others.
import pg from 'pg';
import { activeSellers, jobsDatabaseUrl } from '../lib/jobs-db.mjs';
import { defaultAsOf } from './refresh-analytics.mjs';

const JOB_SUB = '00000000-0000-0000-0000-00000000a0d9';

async function runSeller(client, sellerId, asOf) {
  await client.query('BEGIN');
  try {
    await client.query('SET LOCAL ROLE app_worker');
    await client.query("SELECT set_config('request.jwt.claims', $1, true)", [
      JSON.stringify({ sub: JOB_SUB, role: 'authenticated', seller_id: sellerId }),
    ]);
    const { rows: [r] } = await client.query('SELECT public.refresh_insights($1::date) AS r', [asOf]);
    await client.query('COMMIT');
    return r.r;
  } catch (e) {
    await client.query('ROLLBACK').catch(() => {});
    throw e;
  }
}

async function main() {
  const arg = process.argv.find((a) => a.startsWith('--as-of='))?.split('=')[1];
  const asOf = arg ?? (process.env.ANALYTICS_AS_OF?.trim() || defaultAsOf());
  if (!/^\d{4}-\d{2}-\d{2}$/.test(asOf)) throw new Error(`invalid as-of date: ${asOf}`);
  const client = new pg.Client({ connectionString: jobsDatabaseUrl() });
  await client.connect();
  let failed = 0;
  try {
    for (const s of await activeSellers(client)) {
      try {
        const r = await runSeller(client, s.id, asOf);
        console.log(`✓ ${s.name}: ${r.found} insights, ${r.held_for_data} held for too little data${r.stale_data ? ' (no valid invoice for 14 days)' : ''}, `
          + `${r.auto_executed} done automatically, ${r.waiting_for_owner} waiting for the owner, ${r.expired} expired, ${r.measured} measured (${asOf})`);
        for (const e of r.errors ?? []) { failed++; console.error(`✗ ${s.name}: ${e.feature} — ${e.error}`); }
      } catch (e) {
        failed++;
        console.error(`✗ ${s.name}: ${e.message}`);
      }
    }
  } finally {
    await client.end();
  }
  if (failed) process.exit(1);
}

main().catch((e) => { console.error(`❌ refresh-insights.mjs: ${e.message}`); process.exit(1); });
