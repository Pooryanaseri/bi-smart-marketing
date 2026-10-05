#!/usr/bin/env node
// Nightly job: internal benchmark aggregates (PDF §16) for every industry.
//
//   node scripts/jobs/refresh-benchmark.mjs [--as-of=YYYY-MM-DD] [--days=28]
//
// Runs as app_worker (login app_jobs). refresh_market_stats stores aggregates
// only; groups of fewer than 5 active sellers are stored but never readable
// (RLS), per the prompt's privacy rule. Re-running a day replaces that day.
import pg from 'pg';
import { jobsDatabaseUrl } from '../lib/jobs-db.mjs';
import { defaultAsOf } from './refresh-analytics.mjs';

const arg = (name) => process.argv.find((a) => a.startsWith(`--${name}=`))?.split('=')[1];

async function main() {
  const asOf = arg('as-of') ?? (process.env.ANALYTICS_AS_OF?.trim() || defaultAsOf());
  if (!/^\d{4}-\d{2}-\d{2}$/.test(asOf)) throw new Error(`invalid as-of date: ${asOf}`);
  const days = Number(arg('days') ?? 28);
  const client = new pg.Client({ connectionString: jobsDatabaseUrl() });
  await client.connect();
  try {
    await client.query('BEGIN');
    await client.query('SET LOCAL ROLE app_worker');
    const { rows: [r] } = await client.query('SELECT public.refresh_market_stats($1::date, $2) AS r', [asOf, days]);
    await client.query('COMMIT');
    console.log(`✓ benchmark ${asOf}: ${r.r.groups} groups over ${days} days`);
  } catch (e) {
    await client.query('ROLLBACK').catch(() => {});
    throw e;
  } finally {
    await client.end();
  }
}

main().catch((e) => {
  console.error(`❌ refresh-benchmark: ${e.message}`);
  process.exit(1);
});
