#!/usr/bin/env node
// Nightly job: snapshot RFM and inventory metrics for every active seller.
//
//   node scripts/jobs/refresh-analytics.mjs [--as-of=YYYY-MM-DD] [--force]
//
// Each seller runs in its own transaction as role app_worker with that seller's
// claims; refresh_analytics_snapshots runs as app_definer, where RLS is scoped
// to the same seller. Idempotent per (seller, as_of) via job_runs (GR-04);
// --force recomputes after late data. Up to 3 attempts with backoff per seller,
// and one seller's failure never stops the others.
import path from 'node:path';
import { fileURLToPath } from 'node:url';
import pg from 'pg';
import { forEachSeller, jobsDatabaseUrl } from '../lib/jobs-db.mjs';

const JOB_SUB = '00000000-0000-0000-0000-00000000a0b2';
const MAX_ATTEMPTS = 3;

/** as_of default: today in Asia/Tehran (the business calendar), or ANALYTICS_AS_OF. */
export function defaultAsOf(now = new Date()) {
  return new Intl.DateTimeFormat('en-CA', { timeZone: 'Asia/Tehran' }).format(now);
}

function asOfArg() {
  const arg = process.argv.find((a) => a.startsWith('--as-of='))?.split('=')[1];
  const v = arg ?? process.env.ANALYTICS_AS_OF?.trim() ?? '';
  if (v && !/^\d{4}-\d{2}-\d{2}$/.test(v)) throw new Error(`invalid as-of date: ${v}`);
  return v || defaultAsOf();
}

export async function refreshSeller(client, sellerId, asOf, force = false) {
  await client.query('BEGIN');
  try {
    await client.query('SET LOCAL ROLE app_worker');
    await client.query("SELECT set_config('request.jwt.claims', $1, true)", [
      JSON.stringify({ sub: JOB_SUB, role: 'authenticated', seller_id: sellerId }),
    ]);
    const { rows: [r] } = await client.query('SELECT public.refresh_analytics_snapshots($1::date, $2) AS result', [asOf, force]);
    // local / tourist / wholesaler per customer (0142), stored so pages and the API read it without recomputing
    const { rows: [m] } = await client.query('SELECT public.refresh_market_segments($1::date) AS result', [asOf]);
    await client.query('COMMIT');
    return { ...r.result, market_segments: m.result.customers };
  } catch (e) {
    await client.query('ROLLBACK').catch(() => {});
    throw e;
  }
}

async function main() {
  const asOf = asOfArg();
  const force = process.argv.includes('--force');
  const client = new pg.Client({ connectionString: jobsDatabaseUrl() });
  await client.connect();
  let failed = 0;
  try {
    await forEachSeller(client, async (c, s) => {
      for (let attempt = 1; ; attempt++) {
        try {
          const r = await refreshSeller(c, s.id, asOf, force);
          console.log(`✓ ${s.name}: ${r.customers} customers, ${r.products} products (${r.reused ? 'reused' : `computed in ${r.duration_ms} ms`}, key ${r.idempotency_key})`);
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
    });
  } finally {
    await client.end();
  }
  if (failed) process.exit(1);
}

if (process.argv[1] && fileURLToPath(import.meta.url) === path.resolve(process.argv[1])) {
  main().catch((e) => {
    console.error(`❌ refresh-analytics: ${e.message}`);
    process.exit(1);
  });
}
