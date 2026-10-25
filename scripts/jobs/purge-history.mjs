#!/usr/bin/env node
// Nightly job (migration 0126): keep the per-day outputs (predictions, forecasts, metric snapshots, rules, runs)
// to what is read, so hundreds of stores do not grow the database without end.
//
//   node scripts/jobs/purge-history.mjs [--as-of=YYYY-MM-DD]
//
// Each seller in its own transaction as app_worker with that seller's claim; purge_history runs as app_definer,
// RLS-scoped to the same seller. Idempotent: a re-run the same day deletes nothing more. Up to 3 attempts per seller.
import pg from 'pg';
import { forEachSeller, jobsDatabaseUrl } from '../lib/jobs-db.mjs';
import { isMain } from '../lib/is-main.mjs';
import { defaultAsOf } from './refresh-analytics.mjs';

const JOB_SUB = '00000000-0000-0000-0000-00000000a0da';
const MAX_ATTEMPTS = 3;

export async function runSeller(client, sellerId, asOf) {
  await client.query('BEGIN');
  try {
    await client.query('SET LOCAL ROLE app_worker');
    await client.query("SELECT set_config('request.jwt.claims', $1, true)", [JSON.stringify({ sub: JOB_SUB, role: 'authenticated', seller_id: sellerId })]);
    const { rows: [r] } = await client.query('SELECT public.purge_history($1::date) AS r', [asOf]);
    await client.query('COMMIT');
    return r.r;
  } catch (e) {
    await client.query('ROLLBACK').catch(() => {});
    throw e;
  }
}

async function main() {
  const asOf = process.argv.find((a) => a.startsWith('--as-of='))?.split('=')[1] ?? (process.env.ANALYTICS_AS_OF?.trim() || defaultAsOf());
  if (!/^\d{4}-\d{2}-\d{2}$/.test(asOf)) throw new Error(`invalid as-of date: ${asOf}`);
  const client = new pg.Client({ connectionString: jobsDatabaseUrl() });
  await client.connect();
  let failed = 0;
  try {
    await forEachSeller(client, async (c, s) => {
      for (let attempt = 1; ; attempt++) {
        try {
          const r = await runSeller(c, s.id, asOf);
          const parts = Object.entries(r).filter(([k, v]) => k !== 'as_of' && Number(v) > 0).map(([k, v]) => `${k} ${v}`);
          console.log(`✓ ${s.name}: ${parts.length ? parts.join(', ') : 'nothing'} purged (${asOf})`);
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

if (isMain(import.meta.url)) main().catch((e) => { console.error(`❌ purge-history: ${e.message}`); process.exit(1); });
