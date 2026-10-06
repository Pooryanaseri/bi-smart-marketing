#!/usr/bin/env node
// Nightly job: referral lifecycle (PDF §9): qualify, hold, reward, reverse, expire.
// A referrer is rewarded only after the referee's first valid order passes the return
// window, within the yearly cap; a refund takes back what is left of the reward.
//
//   node scripts/jobs/process-referrals.mjs [--as-of=YYYY-MM-DD]
//
// Each seller in its own transaction as app_worker with that seller's claim;
// process_referrals runs as app_definer, RLS-scoped to the same seller.
// Idempotent (GR-04): every reward and reversal has its own key. Up to 3 attempts per seller.
import pg from 'pg';
import { activeSellers, jobsDatabaseUrl } from '../lib/jobs-db.mjs';
import { defaultAsOf } from './refresh-analytics.mjs';

const JOB_SUB = '00000000-0000-0000-0000-00000000a0b9';
const MAX_ATTEMPTS = 3;

async function runSeller(client, sellerId, asOf) {
  await client.query('BEGIN');
  try {
    await client.query('SET LOCAL ROLE app_worker');
    await client.query("SELECT set_config('request.jwt.claims', $1, true)", [
      JSON.stringify({ sub: JOB_SUB, role: 'authenticated', seller_id: sellerId }),
    ]);
    const { rows: [r] } = await client.query('SELECT public.process_referrals($1::date) AS r', [asOf]);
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
          console.log(`✓ ${s.name}: ${r.qualified} qualified, ${r.rewarded} rewarded, ${r.reversed} reversed, ${r.expired} expired, ${r.capped} capped (${asOf})`);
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

main().catch((e) => { console.error(`❌ process-referrals.mjs: ${e.message}`); process.exit(1); });
