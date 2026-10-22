#!/usr/bin/env node
// Imports orders queued by the shop webhook (migration 0055) through import_batch,
// so they get exactly the checks of a CSV import (statuses, unknown SKUs, amounts).
//
//   node scripts/jobs/process-shop-events.mjs
//
// Per event: only orders newer than what was imported before are kept (the shop's
// modification time; accept_shop_order_versions, migration 0056), so a late or
// replayed delivery never rolls an order back. Then customers (only opt-outs, never
// consent), then invoices; import keys are shop:<event id>:c|i. A rejected row
// (e.g. a SKU the platform does not know) is reported in the import errors, not
// retried; a database error marks the event failed and it is retried at most 3 times.
// Unpaid orders (WooCommerce pending / failed, generic `checkouts`) are recorded as abandoned checkouts (0086), only
// for customers the store already knows.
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
      const outcome = await inTx(async () => {
        const accepted = new Set((await client.query('SELECT public.accept_shop_order_versions($1, $2::jsonb) AS k',
          [ev.integration_id, JSON.stringify(m.versions)])).rows[0].k);
        const invoices = m.invoices.filter((_, i) => accepted.has(m.versions[i].order_key));
        // a WooCommerce event is one order: its customer only comes with a newer version of it
        const customers = ev.kind === 'woocommerce' && !invoices.length ? [] : m.customers;
        // unpaid checkouts (0086): recorded only for customers the store already knows; an unknown buyer is not stored
        const checkouts = {};
        for (const c of m.checkouts ?? []) {
          const r = (await client.query('SELECT public.record_checkout($1, $2::jsonb) AS r', [ev.kind, JSON.stringify(c)])).rows[0].r;
          checkouts[r] = (checkouts[r] ?? 0) + 1;
        }
        if (!invoices.length && !customers.length && Object.keys(checkouts).length) {
          await client.query('SELECT public.complete_shop_event($1, $2, $3, NULL)', [ev.event_id, 'processed', { checkouts }]);
          return 'processed';
        }
        if (!invoices.length && !customers.length) {
          await client.query('SELECT public.complete_shop_event($1, $2, $3, NULL)', [ev.event_id, 'skipped', { reason: 'not_newer' }]);
          return 'skipped';
        }
        const result = { stale_orders: m.invoices.length - invoices.length, ...(Object.keys(checkouts).length ? { checkouts } : {}) };
        for (const [kind, rows, suffix] of [['customers', customers, 'c'], ['invoices', invoices, 'i']]) {
          if (!rows.length) continue;
          const r = (await client.query('SELECT public.import_batch($1, $2, $3::jsonb) AS r', [kind, `shop:${ev.event_id}:${suffix}`, JSON.stringify(rows)])).rows[0].r;
          result[kind] = { batch_id: r.batch_id, inserted: r.inserted, updated: r.updated, rejected: r.rejected, warnings: r.warnings };
          totals.rejected_rows += Number(r.rejected);
        }
        await client.query('SELECT public.complete_shop_event($1, $2, $3, NULL)', [ev.event_id, 'processed', result]);
        return 'processed';
      });
      if (outcome === 'skipped') { totals.skipped++; continue; }
      totals.processed++;
    } catch (e) {
      totals.failed++;
      // a database message may quote row values (names, phones): the log gets the code and constraint only
      console.error(`  event ${ev.event_id}: ${e.code ?? 'error'}${e.constraint ? ` (${e.constraint})` : ''}`);
      await inTx(() => client.query('SELECT public.complete_shop_event($1, $2, NULL, $3)', [ev.event_id, 'failed', e.code ? `database error ${e.code}` : 'worker error']));
    }
  }
  return totals;
}

async function main() {
  if (process.env.SHOP_WEBHOOKS_ENABLED !== 'true') {
    console.log('shop orders: global switch is off (SHOP_WEBHOOKS_ENABLED != "true"); nothing imported');
    return;
  }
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
