#!/usr/bin/env node
// Nightly job (migration 0102): a birthday greeting suggestion (no gift, no offer) for stores that turned it on; the
// execute-suggestions step after it sends them as one measured campaign a day (control group).
//
//   node scripts/jobs/queue-birthdays.mjs [--as-of=YYYY-MM-DD]
//
// Each seller in its own transaction as app_worker with that seller's claim. Idempotent: a rerun the same day adds
// nothing (idempotency_key = birthday:<customer>:<year>). Up to 3 attempts per seller.
import pg from 'pg';
import { isoToJalali, jalaliToIso } from '../../src/lib/jalali.mjs';
import { forEachSeller, jobsDatabaseUrl } from '../lib/jobs-db.mjs';
import { defaultAsOf } from './refresh-analytics.mjs';

const JOB_SUB = '00000000-0000-0000-0000-00000000a0d5';
const MAX_ATTEMPTS = 3;

async function runSeller(client, sellerId, asOf) {
  await client.query('BEGIN');
  try {
    await client.query('SET LOCAL ROLE app_worker');
    await client.query("SELECT set_config('request.jwt.claims', $1, true)", [
      JSON.stringify({ sub: JOB_SUB, role: 'authenticated', seller_id: sellerId }),
    ]);
    const plan = (await client.query('SELECT public.birthday_plan() AS plan')).rows[0].plan;
    let result;
    if (plan?.active) {
      const { jy, jm, jd } = isoToJalali(asOf);
      const tomorrow = new Date(Date.parse(asOf + 'T12:00:00Z') + 86400000).toISOString().slice(0, 10);
      const shortYear = jm === 12 && jd === 29 && isoToJalali(tomorrow).jm === 1;
      const dates = [];
      for (let year = jy - 130; year <= jy; year++) {
        for (const day of shortYear ? [29, 30] : [jd]) {
          const iso = jalaliToIso(year, jm, day);
          if (isoToJalali(iso).jm === jm) dates.push(iso);
        }
      }
      result = await client.query('SELECT public.queue_birthday_letters($1,$2,$3,$4,$5::date[]) AS r', [asOf, jy, jm * 100 + jd, shortYear, dates]);
    } else {
      result = await client.query('SELECT public.queue_birthday_suggestions($1::date) AS r', [asOf]);
    }
    const r = result.rows[0];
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
          console.log(`✓ ${s.name}: ${r} birthday greetings queued (${asOf}, ${Date.now() - t0} ms)`);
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

main().catch((e) => { console.error(`❌ queue-birthdays.mjs: ${e.message}`); process.exit(1); });
