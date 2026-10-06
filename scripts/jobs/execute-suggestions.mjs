#!/usr/bin/env node
// Job: run approved smart suggestions through the campaign gates (PDF §14).
// Groups approved message suggestions into campaigns with a control group,
// submits them (consent, validator, budget, risk) and dispatches approved ones
// (kill switches, quiet hours and frequency cap still apply). --now overrides
// the dispatch time (tests, backfills).
//
//   node scripts/jobs/execute-suggestions.mjs [--as-of=YYYY-MM-DD]
//
// Each seller in its own transaction as app_worker with that seller's claim;
// execute_suggestions runs as app_definer, RLS-scoped to the same seller.
// Idempotent (GR-04): each suggestion joins at most one campaign (campaign_id); a re-run only dispatches what is still waiting. Up to 3 attempts per seller.
import pg from 'pg';
import { activeSellers, jobsDatabaseUrl } from '../lib/jobs-db.mjs';
import { defaultAsOf } from './refresh-analytics.mjs';

const JOB_SUB = '00000000-0000-0000-0000-00000000a0b4';
const MAX_ATTEMPTS = 3;

async function runSeller(client, sellerId, asOf) {
  await client.query('BEGIN');
  try {
    await client.query('SET LOCAL ROLE app_worker');
    await client.query("SELECT set_config('request.jwt.claims', $1, true)", [
      JSON.stringify({ sub: JOB_SUB, role: 'authenticated', seller_id: sellerId }),
    ]);
    const now = process.argv.find((a) => a.startsWith('--now='))?.slice(6) ?? new Date().toISOString();
    const { rows: [r] } = await client.query('SELECT public.execute_suggestions($1::date, $2::timestamptz) AS r', [asOf, now]);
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
          console.log(`✓ ${s.name}: ${r.campaigns_created} campaigns, ${r.campaigns_dispatched} dispatched, ${r.suggestions_settled} suggestions settled, ${r.waiting_for_wallet_or_discount_support} waiting for wallet/discount support`);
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

main().catch((e) => { console.error(`❌ execute-suggestions.mjs: ${e.message}`); process.exit(1); });
