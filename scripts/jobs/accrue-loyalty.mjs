#!/usr/bin/env node
// Nightly job: loyalty points, reversals, expiry and tiers (PDF §12).
// Points only for valid invoices past the return hold; an upgrade queues a low-risk
// notice that the suggestions executor sends through the campaign gates.
//
//   node scripts/jobs/accrue-loyalty.mjs [--as-of=YYYY-MM-DD]
//
// Each seller in its own transaction as app_worker with that seller's claim;
// accrue_loyalty runs as app_definer, RLS-scoped to the same seller.
// Idempotent (GR-04): one earn per invoice, one reversal, one expiry per lot. Up to 3 attempts per seller.
import pg from 'pg';
import { activeSellers, jobsDatabaseUrl } from '../lib/jobs-db.mjs';
import { defaultAsOf } from './refresh-analytics.mjs';

const JOB_SUB = '00000000-0000-0000-0000-00000000a0b8';
const MAX_ATTEMPTS = 3;

async function runSeller(client, sellerId, asOf) {
  await client.query('BEGIN');
  try {
    await client.query('SET LOCAL ROLE app_worker');
    await client.query("SELECT set_config('request.jwt.claims', $1, true)", [
      JSON.stringify({ sub: JOB_SUB, role: 'authenticated', seller_id: sellerId }),
    ]);
    const { rows: [r] } = await client.query('SELECT public.accrue_loyalty($1::date) AS r', [asOf]);
    // 0106: one reward currency: redeemable points become purchase credit the same night
    const { rows: [c] } = await client.query('SELECT public.convert_loyalty_points($1::date) AS c', [asOf]);
    await client.query('COMMIT');
    return { ...r.r, converted: c.c };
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
          console.log(`✓ ${s.name}: ${r.earned} earned, ${r.reversed} reversed, ${r.expired} expired, ${r.upgraded} upgraded, ${r.downgraded} downgraded, ${r.converted.converted} accounts converted to ${r.converted.credit} toman of credit (${asOf})`);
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

main().catch((e) => { console.error(`❌ accrue-loyalty.mjs: ${e.message}`); process.exit(1); });
