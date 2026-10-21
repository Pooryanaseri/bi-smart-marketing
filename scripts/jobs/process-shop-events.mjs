#!/usr/bin/env node
// Imports orders queued by the shop webhook (migration 0055) through import_batch,
// so they get exactly the checks of a CSV import (statuses, unknown SKUs, amounts).
//
//   node scripts/jobs/process-shop-events.mjs
//
// Per event: customers first (no consent is set), then invoices; import keys are
// shop:<event id>:c|i, so a rerun never imports an event twice. A rejected row
// (e.g. a SKU the platform does not know) is reported in the import errors, not
// retried; a database error marks the event failed and it is retried at most 3 times.
import pg from 'pg';
import { activeSellers, jobsDatabaseUrl } from '../lib/jobs-db.mjs';
import { isMain } from '../lib/is-main.mjs';
import { mapShopEvent } from '../lib/shop-mapping.mjs';

const JOB_SUB = '00000000-0000-0000-0000-00000000a0c8';

export async function runSeller(client, sellerId, { limit = 50 } = {}) {
  const inTx = async (fn) => {
    await client.query('BEGIN');
    try {
      await client.query('SET LOCAL ROLE app_worker');
      await client.query("SELECT set_config('request.jwt.claims', $1, true)", [JSON.stringify({ sub: JOB_SUB, role: 'authenticated', seller_id: sellerId })]);
      const r = await fn();
      await client.query('COMMIT');
      return r;
    } catch (e) { await client.query('ROLLBACK').catch(() => {}); throw e; }
  };
  const events = await inTx(async () => (await client.query('SELECT * FROM public.claim_shop_events($1)', [limit])).rows);
  const totals = { processed: 0, skipped: 0, failed: 0, rejected_rows: 0 };
  for (const ev of events) {
    const m = mapShopEvent(ev.kind, ev.payload);
    try {
      if (m.skip) {
        await inTx(() => client.query('SELECT public.complete_shop_event($1, $2, $3, NULL)', [ev.event_id, 'skipped', { reason: m.skip }]));
        totals.skipped++;
        continue;
      }
      await inTx(async () => {
        const result = {};
        for (const [kind, rows, suffix] of [['customers', m.customers, 'c'], ['invoices', m.invoices, 'i']]) {
          if (!rows.length) continue;
          const r = (await client.query('SELECT public.import_batch($1, $2, $3::jsonb) AS r', [kind, `shop:${ev.event_id}:${suffix}`, JSON.stringify(rows)])).rows[0].r;
          result[kind] = { batch_id: r.batch_id, inserted: r.inserted, updated: r.updated, rejected: r.rejected, warnings: r.warnings };
          totals.rejected_rows += Number(r.rejected);
        }
        await client.query('SELECT public.complete_shop_event($1, $2, $3, NULL)', [ev.event_id, 'processed', result]);
      });
      totals.processed++;
    } catch (e) {
      totals.failed++;
      await inTx(() => client.query('SELECT public.complete_shop_event($1, $2, NULL, $3)', [ev.event_id, 'failed', e.message]));
    }
  }
  return totals;
}

async function main() {
  const client = new pg.Client({ connectionString: jobsDatabaseUrl() });
  await client.connect();
  let failed = 0;
  try {
    for (const s of await activeSellers(client)) {
      try {
        const t = await runSeller(client, s.id);
        console.log(`✓ ${s.name}: ${t.processed} imported, ${t.skipped} skipped, ${t.failed} failed, ${t.rejected_rows} rows rejected`);
        if (t.failed) failed++;
      } catch (e) { failed++; console.error(`✗ ${s.name}: ${e.message}`); }
    }
  } finally {
    await client.end();
  }
  if (failed) process.exit(1);
}

if (isMain(import.meta.url)) {
  main().catch((e) => { console.error(`❌ process-shop-events.mjs: ${e.message}`); process.exit(1); });
}
