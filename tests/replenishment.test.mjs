// Migration 0084: replenishment reminders, only for products that repurchase on a cycle (or the owner's cycle).
// Rolled-back transactions on the dev database.
import { after, before, test } from 'node:test';
import assert from 'node:assert/strict';
import { SEED_ANCHOR, seedUuid } from '../scripts/seed.mjs';
import { asClaims, asRole, clearSuggestions, client, expectSqlError, ownerOf, tenant } from './helpers.mjs';

const A = seedUuid('seller:negarin');
const DISPATCH_AT = `${SEED_ANCHOR}T07:00:00Z`;                 // 10:30 Tehran, outside quiet hours
const PRODUCT = seedUuid('test:replenishment:product');
const NAME = 'قهوه آسیاب‌شده';
let db;

before(async () => { db = client(); await db.connect(); });
after(() => db.end());

const q1 = async (sql, params) => (await db.query(sql, params)).rows[0];
const admin = (fn) => asRole(db, 'none', fn, 'authenticated');
const generate = (asOf = SEED_ANCHOR) => asRole(db, 'app_worker', async () =>
  (await q1('SELECT public.generate_suggestions($1::date) AS r', [asOf])).r);
const reminders = () => admin(async () => (await db.query(
  "SELECT * FROM public.smart_suggestions WHERE seller_id = $1 AND suggestion_type = 'replenishment' ORDER BY customer_id", [A])).rows);
const report = async () => (await db.query('SELECT * FROM public.replenishment_report($1::date) WHERE product_id = $2', [SEED_ANCHOR, PRODUCT])).rows[0];

/**
 * A product bought every 30 days: 14 contactable customers, three purchases each (28 intervals of exactly 30 days);
 * the last one 32..38 days ago for the first 7 (due: 1 to 1.5 cycles) and 5..11 days ago for the other 7 (not yet).
 */
async function cyclicProduct() {
  return admin(async () => {
    await clearSuggestions(db);
    await db.query(`INSERT INTO public.products (id, seller_id, sku, name, cost_price, sale_price, is_active)
      VALUES ($1, $2, 'RPL-TEST', $3, 180000, 300000, true)`, [PRODUCT, A, NAME]);
    await db.query(`INSERT INTO public.inventory_events (seller_id, product_id, event_type, quantity, occurred_at, source)
      VALUES ($1, $2, 'receipt', 1000, app.day_start($3::date) - interval '200 days', 'manual')`, [A, PRODUCT, SEED_ANCHOR]);
    const custs = (await db.query(`SELECT id FROM public.customers WHERE seller_id = $1 AND consent_sms AND NOT archived_for_marketing
      AND erased_at IS NULL AND NOT app.in_global_holdout($1, id) ORDER BY id LIMIT 14`, [A])).rows.map((r) => r.id);
    assert.equal(custs.length, 14);
    for (const [k, c] of custs.entries()) {
      const last = k < 7 ? 32 + k : 5 + k - 7;
      for (const back of [last + 60, last + 30, last]) {
        const inv = (await q1(`INSERT INTO public.invoices (seller_id, customer_id, order_number, status, subtotal, total_amount, net_profit, purchased_at)
          VALUES ($1, $2, $3, 'completed', 300000, 300000, 120000, app.day_start($4::date - $5::int) + interval '12 hours') RETURNING id`,
        [A, c, `RPL-${k}-${back}`, SEED_ANCHOR, back])).id;
        await db.query(`INSERT INTO public.invoice_items (seller_id, invoice_id, product_id, quantity, unit_price, cost_price, net_profit)
          VALUES ($1, $2, $3, 1, 300000, 180000, 120000)`, [A, inv, PRODUCT]);
      }
    }
    return { due: custs.slice(0, 7), notYet: custs.slice(7) };
  });
}

test('cycles: the seed\'s clothing repeats at random (irregular); a product bought every 30 days has a 30-day cycle', async () => {
  await asClaims(db, ownerOf(A), async () => {
    const seed = (await db.query('SELECT verdict, intervals, cv FROM public.replenishment_report($1::date)', [SEED_ANCHOR])).rows;
    assert.ok(seed.length > 0 && seed.every((r) => ['irregular', 'insufficient'].includes(r.verdict)));
    for (const r of seed.filter((x) => x.verdict === 'irregular')) assert.ok(r.intervals >= 20 && Number(r.cv) > 0.5);
    for (const r of seed.filter((x) => x.verdict === 'insufficient')) assert.ok(r.intervals < 20);
    const { due } = await cyclicProduct();
    const r = await report();
    assert.deepEqual([r.verdict, r.source, r.cycle_days, r.intervals, r.buyers, r.repeat_buyers, Number(r.median_days), Number(r.cv)],
      ['regular', 'data', 30, 28, 14, 14, 30, 0]);
    assert.equal(r.due_customers, due.length);
  });
});

test('a due customer gets one reminder with its evidence and positive expected profit; not-yet customers get none', async () => {
  await asClaims(db, ownerOf(A), async () => {
    const { due, notYet } = await cyclicProduct();
    await generate();
    const rows = await reminders();
    assert.ok(rows.length > 0);
    for (const s of rows) {
      assert.ok(due.includes(s.customer_id), 'only customers 1 to 1.5 cycles after their last purchase');
      assert.equal(s.product_id, PRODUCT);
      assert.deepEqual([s.status, s.recommended_incentive, s.recommended_channel, s.reason_code, s.engine],
        ['approved', 'none', 'sms', 'replenishment_cycle', 'recommender']);
      const m = s.reason_metadata_json;
      assert.deepEqual([m.replenishment.cycle.days, m.replenishment.cycle.source, m.replenishment.quantity], [30, 'data', 1]);
      assert.ok(m.replenishment.days_since >= 30 && m.replenishment.days_since < 45);
      const e = Math.round((Number(m.uplift.used_uplift_pp) / 100) * 1 * 120000) - Number(m.message_cost);
      assert.equal(Number(s.expected_net_profit), e);
      assert.ok(e > 0, 'GR-06');
      assert.equal(m.uplift.objective, 'replenishment');
    }
    // a due customer without a reminder already has another SMS suggestion open (one message at a time)
    const open = await admin(async () => (await db.query(`SELECT DISTINCT customer_id FROM public.smart_suggestions WHERE seller_id = $1
      AND recommended_channel = 'sms' AND status IN ('pending_approval', 'approved', 'scheduled') AND suggestion_type <> 'replenishment'`, [A])).rows
      .map((x) => x.customer_id));
    for (const c of due) assert.ok(rows.some((s) => s.customer_id === c) || open.includes(c), c);
    for (const c of rows.map((s) => s.customer_id)) assert.ok(!open.includes(c), 'never two open SMS suggestions');
    assert.ok(!rows.some((s) => notYet.includes(s.customer_id)));

    // once per purchase: sent, then the next days create no second reminder for the same purchase
    await admin(() => db.query("UPDATE public.smart_suggestions SET status = 'executed', executed_at = now() WHERE seller_id = $1 AND suggestion_type = 'replenishment'", [A]));
    await generate('2026-10-02');
    await generate('2026-10-05');
    const again = (await reminders()).filter((s) => s.status !== 'executed' && rows.some((x) => x.customer_id === s.customer_id));
    assert.equal(again.length, 0);
  });
});

test('the owner sets, switches off or clears a cycle (audited); staff cannot; inactive or unprofitable -> no reminder', async () => {
  await asClaims(db, tenant(A), async () => {
    await expectSqlError(db, 'SELECT public.set_product_replenish_days($1, 30)', [seedUuid('test:any')], '42501');
  });
  await asClaims(db, ownerOf(A), async () => {
    await cyclicProduct();
    await expectSqlError(db, 'SELECT public.set_product_replenish_days($1, 400)', [PRODUCT], '22023');
    await expectSqlError(db, 'SELECT public.set_product_replenish_days($1, 30)', [seedUuid('test:no-such-product')], 'P0002');
    await expectSqlError(db, 'UPDATE public.products SET replenish_days = 30 WHERE id = $1', [PRODUCT], '42501');
    // off: no reminders
    await db.query('SELECT public.set_product_replenish_days($1, 0)', [PRODUCT]);
    assert.deepEqual([(await report()).verdict, (await report()).cycle_days], ['owner_off', null]);
    await generate();
    assert.equal((await reminders()).length, 0);
    // the owner's cycle wins over the data: 45 days -> the 32..38-day customers are not due yet
    await db.query('SELECT public.set_product_replenish_days($1, 45)', [PRODUCT]);
    const r = await report();
    assert.deepEqual([r.verdict, r.source, r.cycle_days, r.due_customers], ['owner_set', 'owner', 45, 0]);
    // cleared: learnt from sales again
    await db.query('SELECT public.set_product_replenish_days($1, NULL)', [PRODUCT]);
    assert.equal((await report()).verdict, 'regular');
    const audit = await admin(async () => (await db.query(`SELECT action, before, after FROM public.audit_log
      WHERE seller_id = $1 AND entity_id = $2 ORDER BY seq`, [A, PRODUCT])).rows);
    assert.deepEqual(audit.map((x) => [x.action, x.after.replenish_days]), [['product.updated', 0], ['product.updated', 45], ['product.updated', null]]);
    // inactive product: nothing to remind of
    await admin(() => db.query('UPDATE public.products SET is_active = false WHERE id = $1', [PRODUCT]));
    await generate();
    assert.equal((await reminders()).length, 0);
  });
});

test('not profitable -> an explicit no action, never a reminder', async () => {
  await asClaims(db, ownerOf(A), async () => {
    await cyclicProduct();
    await admin(() => db.query('UPDATE public.messaging_settings SET cost_per_message_sms = 90000000 WHERE seller_id = $1', [A]));
    await generate();
    assert.equal((await reminders()).length, 0);
    const na = await admin(async () => (await db.query(`SELECT * FROM public.smart_suggestions WHERE seller_id = $1 AND product_id = $2
      AND suggestion_type = 'no_action'`, [A, PRODUCT])).rows);
    assert.ok(na.length > 0);
    assert.ok(na.every((s) => s.reason_code === 'expected_net_profit_not_positive' && s.status === 'cancelled' && s.reason_metadata_json.replenishment));
  });
});

test('execution: a replenishment campaign per product with its name, no number or deadline, and a control group', async () => {
  await asClaims(db, ownerOf(A), async () => {
    await cyclicProduct();
    await generate();
    const n = (await reminders()).length;
    const r = await asRole(db, 'app_worker', async () =>
      (await q1('SELECT public.execute_suggestions($1::date, $2::timestamptz) AS r', [SEED_ANCHOR, DISPATCH_AT])).r);
    assert.ok(r.campaigns_created > 0);
    const c = await admin(() => q1(`SELECT DISTINCT c.objective, c.message, c.incentive_type, c.control_group_pct, c.tone
      FROM public.campaigns c JOIN public.smart_suggestions s ON s.seller_id = c.seller_id AND s.campaign_id = c.id
      WHERE s.seller_id = $1 AND s.suggestion_type = 'replenishment'`, [A]));
    assert.deepEqual([c.objective, c.incentive_type, c.control_group_pct, c.tone], ['replenishment', 'none', 20, 'friendly']);
    assert.ok(c.message.includes(NAME));
    assert.doesNotMatch(c.message, /[0-9۰-۹]/, 'GR-05: no number, no deadline');
    assert.deepEqual(await admin(async () => (await q1('SELECT app.message_claims($1) AS r', [c.message])).r), []);
    assert.equal((await reminders()).filter((s) => s.campaign_id).length, n);
  });
});
