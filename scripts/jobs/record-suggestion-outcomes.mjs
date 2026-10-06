#!/usr/bin/env node
// Nightly job: 7-day outcome of executed suggestions (PDF §15 learning loop).
// Writes action_outcome_logs rows and measures the suggestion campaigns, so the
// next suggestions use the measured uplift and the escalation ladder.
//
//   node scripts/jobs/record-suggestion-outcomes.mjs [--as-of=YYYY-MM-DD]
//
// Each seller in its own transaction as app_worker with that seller's claim;
// record_suggestion_outcomes runs as app_definer, RLS-scoped to the same seller.
// Idempotent (GR-04): one outcome row per suggestion; a re-run records nothing twice. Up to 3 attempts per seller.
import pg from 'pg';
import { activeSellers, jobsDatabaseUrl } from '../lib/jobs-db.mjs';
import { defaultAsOf } from './refresh-analytics.mjs';

const JOB_SUB = '00000000-0000-0000-0000-00000000a0b5';
const MAX_ATTEMPTS = 3;

async function runSeller(client, sellerId, asOf) {
  await client.query('BEGIN');
  try {
    await client.query('SET LOCAL ROLE app_worker');
    await client.query("SELECT set_config('request.jwt.claims', $1, true)", [
      JSON.stringify({ sub: JOB_SUB, role: 'authenticated', seller_id: sellerId }),
    ]);
    const { rows: [r] } = await client.query('SELECT public.record_suggestion_outcomes($1::date) AS r', [asOf]);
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
      for (let attempt = 1; ; attempt++) {
        try {
          const r = await runSeller(client, s.id, asOf);
          console.log(`✓ ${s.name}: ${r.outcomes_recorded} outcomes, ${r.campaigns_measured} campaigns measured (${asOf})`);
          break;
        } catch (e) {
          if (attempt >= MAX_ATTEMPTS) { failed++; console.error(`✗ ${s.name}: giving up after ${attempt} attempts — ${e.message}`); break; }
          await new Promise((res) => setTimeout(res, 500 * 2 ** (attempt - 1)));
        }
      }
    }
  } finally {
    await client.end();
  }
  if (failed) process.exit(1);
}

main().catch((e) => { console.error(`❌ record-suggestion-outcomes.mjs: ${e.message}`); process.exit(1); });
