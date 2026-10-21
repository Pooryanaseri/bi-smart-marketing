#!/usr/bin/env node
// Nightly accounting job (migration 0069), last step of the nightly chain in scripts/worker.mjs:
//   1. books each active recurring expense (rent, salary, …) on its day of the Jalali month, for this month and
//      the one before (a night the worker missed is caught up; the key rule + month books a month only once);
//   2. retries the imported sales that could not be booked (0064).
//
//   node scripts/jobs/accounting-autopilot.mjs [--today=YYYY-MM-DD]
//
// Each seller in its own transaction as app_worker with that seller's claim. A failure is kept on the rule or the
// posting for the owner (reports tab, morning SMS) and never stops the other sellers.
import pg from 'pg';
import { activeSellers, jobsDatabaseUrl } from '../lib/jobs-db.mjs';
import { isMain } from '../lib/is-main.mjs';
import { isoToJalali, jalaliToIso } from '../../src/lib/jalali.mjs';

const JOB_SUB = '00000000-0000-0000-0000-00000000a0c9';

const monthLength = (jy, jm) => (jm <= 6 ? 31 : jm <= 11 ? 30 : isoToJalali(jalaliToIso(jy, 12, 30)).jm === 12 ? 30 : 29);
const pad = (n) => String(n).padStart(2, '0');

/**
 * The (period, date) a rule with day `day` is due in, for the Jalali month of `todayIso` and the month before:
 * a day past the month's end is its last day (day 31 in Mehr = 30 Mehr). Pure, tested.
 */
export function duePeriods(todayIso, day) {
  const t = isoToJalali(todayIso);
  const prev = t.jm === 1 ? { jy: t.jy - 1, jm: 12 } : { jy: t.jy, jm: t.jm - 1 };
  return [prev, { jy: t.jy, jm: t.jm }].map(({ jy, jm }) => ({
    period: `${jy}-${pad(jm)}`,
    date: jalaliToIso(jy, jm, Math.min(day, monthLength(jy, jm))),
  })).filter((p) => p.date <= todayIso);
}

export async function runSeller(client, sellerId, todayIso) {
  await client.query('BEGIN');
  try {
    await client.query('SET LOCAL ROLE app_worker');
    await client.query("SELECT set_config('request.jwt.claims', $1, true)", [JSON.stringify({ sub: JOB_SUB, role: 'authenticated', seller_id: sellerId })]);
    const out = { posted: 0, errors: 0, retried: 0 };
    for (const r of (await client.query('SELECT id, day_of_month FROM public.acc_autopilot_rules()')).rows) {
      for (const p of duePeriods(todayIso, r.day_of_month)) {
        const s = (await client.query('SELECT public.acc_autopilot_post_recurring($1, $2, $3::date) AS s', [r.id, p.period, p.date])).rows[0].s;
        if (s === 'posted') out.posted++;
        if (s === 'error') out.errors++;
      }
    }
    out.retried = Number((await client.query('SELECT public.acc_autopilot_retry_imported() AS n')).rows[0].n);
    await client.query('COMMIT');
    return out;
  } catch (e) {
    await client.query('ROLLBACK').catch(() => {});
    throw e;
  }
}

async function main() {
  const today = process.argv.find((a) => a.startsWith('--today='))?.split('=')[1]
    ?? new Intl.DateTimeFormat('en-CA', { timeZone: 'Asia/Tehran' }).format(new Date());
  if (!/^\d{4}-\d{2}-\d{2}$/.test(today)) throw new Error(`invalid --today: ${today}`);
  const client = new pg.Client({ connectionString: jobsDatabaseUrl() });
  await client.connect();
  let failed = 0;
  try {
    for (const s of await activeSellers(client)) {
      try {
        const r = await runSeller(client, s.id, today);
        console.log(`✓ ${s.name}: ${r.posted} recurring booked, ${r.retried} imported sales booked on retry${r.errors ? `, ${r.errors} kept for the owner` : ''}`);
      } catch (e) { failed++; console.error(`✗ ${s.name}: ${e.message}`); }
    }
  } finally {
    await client.end();
  }
  if (failed) process.exit(1);
}

if (isMain(import.meta.url)) main().catch((e) => { console.error(`❌ accounting-autopilot.mjs: ${e.message}`); process.exit(1); });
