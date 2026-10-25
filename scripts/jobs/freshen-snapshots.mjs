#!/usr/bin/env node
// Hourly (0122): keeps today's nightly snapshots in step with late changes. For every store it asks the two
// snapshot functions again; each reuses its run while it still matches the sales (cheap), and computes again when
// an invoice changed after it was made (an import, an edit). Without this, the dashboard, KPI and basket pages of
// that store would compute live (slow) until the next night. Nothing else of the nightly chain runs here.
//
//   node scripts/jobs/freshen-snapshots.mjs [--as-of=YYYY-MM-DD]
import path from 'node:path';
import { fileURLToPath } from 'node:url';
import pg from 'pg';
import { activeSellers, jobsDatabaseUrl } from '../lib/jobs-db.mjs';
import { defaultAsOf } from './refresh-analytics.mjs';

const JOB_SUB = '00000000-0000-0000-0000-00000000a0b9';

async function freshen(client, sellerId, asOf) {
  await client.query('BEGIN');
  try {
    await client.query('SET LOCAL ROLE app_worker');
    await client.query("SELECT set_config('request.jwt.claims', $1, true)", [JSON.stringify({ sub: JOB_SUB, role: 'authenticated', seller_id: sellerId })]);
    const a = (await client.query('SELECT public.refresh_analytics_snapshots($1::date, false) AS r', [asOf])).rows[0].r;
    const b = (await client.query('SELECT public.refresh_product_affinity_rules($1::date) AS r', [asOf])).rows[0].r;
    await client.query('COMMIT');
    return { analytics: !a.reused, basket: !b.reused };
  } catch (e) {
    await client.query('ROLLBACK').catch(() => {});
    throw e;
  }
}

async function main() {
  const arg = process.argv.find((x) => x.startsWith('--as-of='))?.split('=')[1] ?? process.env.ANALYTICS_AS_OF?.trim();
  if (arg && !/^\d{4}-\d{2}-\d{2}$/.test(arg)) throw new Error(`invalid as-of date: ${arg}`);
  const asOf = arg || defaultAsOf();
  const client = new pg.Client({ connectionString: jobsDatabaseUrl() });
  await client.connect();
  let failed = 0, rebuilt = 0;
  try {
    for (const s of await activeSellers(client)) {
      try {
        const r = await freshen(client, s.id, asOf);
        if (r.analytics || r.basket) { rebuilt++; console.log(`↻ ${s.name}: rebuilt ${[r.analytics && 'analytics', r.basket && 'basket'].filter(Boolean).join(' + ')}`); }
      } catch (e) {
        failed++;
        console.error(`✗ ${s.name}: ${e.message}; other stores continue`);
      }
    }
  } finally { await client.end(); }
  console.log(`freshen-snapshots ${asOf}: ${rebuilt} store(s) rebuilt${failed ? `, ${failed} failed` : ''}`);
  if (failed) process.exit(1);
}

if (process.argv[1] && fileURLToPath(import.meta.url) === path.resolve(process.argv[1])) {
  main().catch((e) => { console.error(`❌ freshen-snapshots: ${e.message}`); process.exit(1); });
}
