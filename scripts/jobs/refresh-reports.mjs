#!/usr/bin/env node
// Nightly job (migration 0092): the returns, repeat-purchase and discount-response reports of the day, stored so their
// (0173: and each profit-goal tool's promise of the night, for the goal scorecard; 0178: success fees of ended terms)
// pages read them instead of computing a year of sales on every view (they compute live again once the data changes).
//
//   node scripts/jobs/refresh-reports.mjs [--as-of=YYYY-MM-DD]
//
// Each seller in its own transaction as app_worker with that seller's claim. Idempotent: a rerun overwrites the
// day's rows. Up to 3 attempts per seller.
import pg from 'pg';
import { forEachSeller, jobsDatabaseUrl } from '../lib/jobs-db.mjs';
import { defaultAsOf } from './refresh-analytics.mjs';

const JOB_SUB = '00000000-0000-0000-0000-00000000a0d2';
const MAX_ATTEMPTS = 3;

async function runSeller(client, sellerId, asOf) {
  await client.query('BEGIN');
  try {
    await client.query('SET LOCAL ROLE app_worker');
    await client.query("SELECT set_config('request.jwt.claims', $1, true)", [
      JSON.stringify({ sub: JOB_SUB, role: 'authenticated', seller_id: sellerId }),
    ]);
    const { rows: [r] } = await client.query('SELECT public.store_report_snapshots($1::date) AS r', [asOf]);
    // 0173: the night's promise of every profit-goal tool, for «کارنامه ابزارها»
    await client.query('SELECT public.keep_goal_levers($1::date)', [asOf]);
    // 0178: the success fee of every ended term, settled once its goal period is 7 days past (idempotent)
    await client.query('SELECT public.success_fees_settle($1::date)', [asOf]);
    // 0190: each ended committed goal judged once against the guarantee (idempotent)
    await client.query('SELECT public.goal_guarantee_settle($1::date)', [asOf]);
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
    await forEachSeller(client, async (c, s) => {
      for (let attempt = 1; ; attempt++) {
        try {
          const t0 = Date.now();
          const r = await runSeller(c, s.id, asOf);
          console.log(`✓ ${s.name}: ${r.stored} reports stored for ${asOf} in ${Date.now() - t0} ms, ${r.purged} old ones removed`);
          break;
        } catch (e) {
          if (attempt >= MAX_ATTEMPTS) { failed++; console.error(`✗ ${s.name}: giving up after ${attempt} attempts — ${e.message}`); break; }
          await new Promise((res) => setTimeout(res, 500 * 2 ** (attempt - 1)));
        }
      }
    });
  } finally {
    await client.end();
  }
  if (failed) process.exit(1);
}

main().catch((e) => { console.error(`❌ refresh-reports.mjs: ${e.message}`); process.exit(1); });
