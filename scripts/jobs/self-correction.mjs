#!/usr/bin/env node
// Nightly job: self-correction proposals from measured uplift (PDF §15; migration 0036).
//
//   node scripts/jobs/self-correction.mjs [--as-of=YYYY-MM-DD]
//
// Runs after the outcome job. Proposes (never applies) a lower unproven-uplift cap when incentive
// campaigns measured significantly less than it, and a 90-day suppression of objective × segment
// strata that measured significantly unprofitable. The owner decides (GR-07).
// Each seller in its own transaction as app_worker with that seller's claim. Idempotent.
import pg from 'pg';
import { activeSellers, jobsDatabaseUrl } from '../lib/jobs-db.mjs';
import { defaultAsOf } from './refresh-analytics.mjs';

const JOB_SUB = '00000000-0000-0000-0000-00000000a0bd';

async function main() {
  const arg = process.argv.find((a) => a.startsWith('--as-of='))?.split('=')[1];
  const asOf = arg ?? (process.env.ANALYTICS_AS_OF?.trim() || defaultAsOf());
  if (!/^\d{4}-\d{2}-\d{2}$/.test(asOf)) throw new Error(`invalid as-of date: ${asOf}`);
  const client = new pg.Client({ connectionString: jobsDatabaseUrl() });
  await client.connect();
  let failed = 0;
  try {
    for (const s of await activeSellers(client)) {
      await client.query('BEGIN');
      try {
        await client.query('SET LOCAL ROLE app_worker');
        await client.query("SELECT set_config('request.jwt.claims', $1, true)", [JSON.stringify({ sub: JOB_SUB, role: 'authenticated', seller_id: s.id })]);
        const r = (await client.query('SELECT public.propose_corrections($1::date) AS r', [asOf])).rows[0].r;
        await client.query('COMMIT');
        console.log(`✓ ${s.name}: ${r.cap_proposals} cap and ${r.suppression_proposals} suppression proposals (${asOf}); the owner decides`);
      } catch (e) {
        await client.query('ROLLBACK').catch(() => {});
        failed++;
        console.error(`✗ ${s.name}: ${e.message}`);
      }
    }
  } finally {
    await client.end();
  }
  if (failed) process.exit(1);
}

main().catch((e) => { console.error(`❌ self-correction.mjs: ${e.message}`); process.exit(1); });
