#!/usr/bin/env node
// Background job: persist active Market Basket rules for every active seller.
//
//   node scripts/jobs/refresh-affinity.mjs [--as-of=YYYY-MM-DD]
//
// Tenant safety (GR-03): the connection is used only to LIST seller ids. Each
// seller is then processed inside its own transaction as role app_worker with
// that seller's claims; the refresh function runs as app_definer, where RLS is
// scoped to the same seller.
// Idempotency (GR-04): the SQL job keys runs by 'market_basket:<as_of>'; a
// repeated run for the same day returns the stored result.
// Retries (GR-07 in the kit): up to 3 attempts with exponential backoff.
import path from 'node:path';
import { fileURLToPath } from 'node:url';
import pg from 'pg';
import { activeSellers, jobsDatabaseUrl } from '../lib/jobs-db.mjs';

const JOB_SUB = '00000000-0000-0000-0000-00000000a0b1';
const MAX_ATTEMPTS = 3;

function asOfArg() {
  const arg = process.argv.find((a) => a.startsWith('--as-of='))?.split('=')[1];
  const v = arg ?? process.env.ANALYTICS_AS_OF?.trim() ?? '';
  if (v && !/^\d{4}-\d{2}-\d{2}$/.test(v)) throw new Error(`invalid as-of date: ${v}`);
  // default: today on the business calendar (Asia/Tehran), like the dashboard
  return v || new Intl.DateTimeFormat('en-CA', { timeZone: 'Asia/Tehran' }).format(new Date());
}

async function refreshSeller(client, sellerId, asOf) {
  await client.query('BEGIN');
  try {
    await client.query('SET LOCAL ROLE app_worker');
    await client.query("SELECT set_config('request.jwt.claims', $1, true)", [
      JSON.stringify({ sub: JOB_SUB, role: 'authenticated', seller_id: sellerId }),
    ]);
    const { rows: [r] } = await client.query('SELECT public.refresh_product_affinity_rules($1::date) AS result', [asOf]);
    // personal recommendations (migration 0048): item-item similarity + its offline evaluation
    const { rows: [sim] } = await client.query('SELECT public.refresh_product_similarity($1::date) AS result', [asOf]);
    await client.query('COMMIT');
    return { ...r.result, similarity: sim.result };
  } catch (e) {
    await client.query('ROLLBACK').catch(() => {});
    throw e;
  }
}

async function main() {
  const asOf = asOfArg();
  const client = new pg.Client({ connectionString: jobsDatabaseUrl() });
  await client.connect();
  let failed = 0;
  try {
    const sellers = await activeSellers(client);
    for (const s of sellers) {
      for (let attempt = 1; ; attempt++) {
        try {
          const r = await refreshSeller(client, s.id, asOf);
          console.log(`✓ ${s.name}: ${r.active_rules} active rules (${r.reused ? 'reused' : 'computed'}, key ${r.idempotency_key}); `
            + `${r.similarity.pairs} similar product pairs, personal hit rate ${r.similarity.hit_rate_personal ?? '—'} vs best sellers ${r.similarity.hit_rate_popularity ?? '—'} (${r.similarity.test_customers} test customers)`);
          break;
        } catch (e) {
          if (attempt >= MAX_ATTEMPTS) {
            failed++;
            console.error(`✗ ${s.name}: giving up after ${attempt} attempts — ${e.message}`);
            break;
          }
          const wait = 500 * 2 ** (attempt - 1);
          console.warn(`… ${s.name}: attempt ${attempt} failed (${e.message}); retrying in ${wait}ms`);
          await new Promise((res) => setTimeout(res, wait));
        }
      }
    }
  } finally {
    await client.end();
  }
  if (failed) process.exit(1);
}

if (process.argv[1] && fileURLToPath(import.meta.url) === path.resolve(process.argv[1])) {
  main().catch((e) => {
    console.error(`❌ refresh-affinity: ${e.message}`);
    process.exit(1);
  });
}
