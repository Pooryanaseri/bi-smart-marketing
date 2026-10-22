// Migration 0086: abandoned checkouts and the cart reminder (known customers with SMS consent only).
// Rolled-back transactions on the dev database.
import { after, before, test } from 'node:test';
import assert from 'node:assert/strict';
import { SEED_ANCHOR, seedUuid } from '../scripts/seed.mjs';
import { asClaims, asRole, clearSuggestions, client, ownerOf } from './helpers.mjs';

const A = seedUuid('seller:negarin');
const B = seedUuid('seller:arian');
const JOB = (seller) => ({ sub: '00000000-0000-0000-0000-00000000a0c8', role: 'authenticated', seller_id: seller });
const DISPATCH_AT = `${SEED_ANCHOR}T07:00:00Z`;                 // 10:30 Tehran, outside quiet hours
let db;

before(async () => { db = client(); await db.connect(); });
after(() => db.end());

const q1 = async (sql, params) => (await db.query(sql, params)).rows[0];
const admin = (fn) => asRole(db, 'none', fn, 'app_worker');
const record = async (c) => (await q1("SELECT public.record_checkout('woocommerce', $1::jsonb) AS r", [JSON.stringify(c)])).r;
const generate = async (asOf = SEED_ANCHOR) => (await q1('SELECT public.generate_suggestions($1::date) AS r', [asOf])).r;
const checkout = (key) => admin(() => q1('SELECT * FROM public.abandoned_checkouts WHERE seller_id = $1 AND checkout_key = $2', [A, key]));
const reminders = () => admin(async () => (await db.query(
  "SELECT * FROM public.smart_suggestions WHERE seller_id = $1 AND suggestion_type = 'abandoned_cart' ORDER BY created_at", [A])).rows);
/** hours before the start of the anchor day (Tehran) */
const startedAt = (hours) => admin(async () => (await q1(`SELECT (app.day_start($1::date) - make_interval(hours => $2))::text AS t`, [SEED_ANCHOR, hours])).t);

/** contactable customers with no purchase in the last day, and two in-stock active products with a margin */
async function fixtures() {
  return admin(async () => {
    await clearSuggestions(db);
    const custs = (await db.query(`SELECT c.id, c.code, c.phone FROM public.customers c WHERE c.seller_id = $1 AND c.consent_sms AND NOT c.archived_for_marketing
        AND c.erased_at IS NULL AND NOT app.in_global_holdout($1, c.id) AND NOT app.is_fatigued($1, c.id, app.day_start($2::date))
        AND NOT EXISTS (SELECT 1 FROM public.invoices i WHERE i.customer_id = c.id AND i.purchased_at >= app.day_start($2::date) - interval '2 days')
      ORDER BY c.id LIMIT 4`, [A, SEED_ANCHOR])).rows;
    const noConsent = (await q1('SELECT id, code FROM public.customers WHERE seller_id = $1 AND NOT consent_sms AND erased_at IS NULL ORDER BY id LIMIT 1', [A]));
    await db.query("SELECT set_config('request.jwt.claims', $1, true)", [JSON.stringify(JOB(A))]);
    const prods = (await db.query(`SELECT p.id, p.sku, p.sale_price, p.cost_price FROM public.inventory_intelligence($1::date) i
      JOIN public.products p ON p.id = i.product_id WHERE i.seller_id = $2 AND i.on_hand >= 5 AND p.is_active AND p.sale_price > p.cost_price
      ORDER BY p.sku LIMIT 2`, [SEED_ANCHOR, A])).rows;
    assert.equal(custs.length, 4);
    assert.equal(prods.length, 2);
    return { custs, noConsent, prods };
  });
}
const cart = (key, cust, prods, at, over = {}) => ({
  checkout_id: key, customer_code: cust.code, started_at: at, total_amount: prods.reduce((a, p) => a + Number(p.sale_price), 0),
  items: prods.map((p) => ({ sku: p.sku, quantity: 1, unit_price: Number(p.sale_price) })), ...over,
});

test('record_checkout: only known customers (code, else mobile) and known products; never for an unknown buyer', async () => {
  await asClaims(db, JOB(A), async () => {
    const { custs, prods } = await fixtures();
    const at = await startedAt(10);
    assert.equal(await record(cart('WC-1', { code: 'WC-P09990000000' }, prods, at, { phone: '09990000000' })), 'no_customer');
    assert.equal((await admin(() => q1('SELECT count(*)::int AS n FROM public.abandoned_checkouts WHERE seller_id = $1', [A]))).n, 0, 'nothing stored');
    assert.equal(await record(cart('WC-2', custs[0], prods, at)), 'recorded');
    assert.equal(await record(cart('WC-2', custs[0], prods.slice(0, 1), at)), 'updated');
    assert.equal((await checkout('WC-2')).items.length, 1);
    // matched by mobile when the code is unknown (a guest checkout of a known customer); the seed's phones are placeholders
    await admin(() => db.query("UPDATE public.customers SET phone = '09120007788' WHERE id = $1", [custs[1].id]));
    assert.equal(await record(cart('WC-3', { code: 'WC-P-unknown' }, prods, at, { phone: '+98 912 000 7788' })), 'recorded');
    assert.equal((await checkout('WC-3')).customer_id, custs[1].id);
    assert.equal(await record(cart('WC-4', custs[0], [{ sku: 'NO-SUCH-SKU', sale_price: 1 }], at)), 'no_items');
    assert.equal(await record(cart('WC-5', custs[0], prods, '2099-01-01T00:00:00Z')), 'invalid');
    assert.equal(await record(cart('', custs[0], prods, at)), 'invalid');
    // an order of the same number already completed is no abandoned checkout (a late replay)
    await admin(() => db.query(`INSERT INTO public.invoices (seller_id, customer_id, order_number, status, subtotal, total_amount, net_profit, purchased_at)
      VALUES ($1, $2, 'WC-6', 'completed', 1, 1, 0, $3::timestamptz)`, [A, custs[0].id, at]));
    assert.equal(await record(cart('WC-6', custs[0], prods, at)), 'already_ordered');
    // only the worker records; a member cannot write the table directly
    for (const role of ['authenticated', 'anon']) {
      assert.equal((await q1("SELECT has_function_privilege($1, 'public.record_checkout(text, jsonb)', 'EXECUTE') AS x", [role])).x, false);
    }
  }, 'app_worker');
});

test('the morning after: one reminder per checkout, evidence and positive expected profit; recovered, expired, no consent, out of stock -> none', async () => {
  await asClaims(db, JOB(A), async () => {
    const { custs, noConsent, prods } = await fixtures();
    const at = await startedAt(10);
    await record(cart('WC-10', custs[0], prods, at));                                     // reminded
    await record(cart('WC-11', custs[1], prods, at));                                     // buys afterwards: recovered
    await admin(() => db.query(`INSERT INTO public.invoices (seller_id, customer_id, order_number, status, subtotal, total_amount, net_profit, purchased_at)
      VALUES ($1, $2, 'WC-11-PAID', 'completed', 1, 1, 0, $3::timestamptz + interval '2 hours')`, [A, custs[1].id, at]));
    await record(cart('WC-12', custs[2], prods, await startedAt(8 * 24)));               // older than 7 days: expired
    await record(cart('WC-13', noConsent, prods, at));                                   // no SMS consent: recorded, never messaged
    await record(cart('WC-14', custs[3], prods, at));                                    // an item goes out of stock
    await admin(() => db.query(`INSERT INTO public.inventory_events (seller_id, product_id, event_type, quantity, occurred_at, source)
      SELECT $1, $2, 'adjustment', -i.on_hand, app.day_start($3::date) - interval '1 hour', 'manual'
      FROM public.inventory_intelligence($3::date) i WHERE i.product_id = $2`, [A, prods[1].id, SEED_ANCHOR]));
    // (the stock change affects every cart with that product: keep WC-10 and WC-14 apart by re-recording WC-10 with the first product only)
    await record(cart('WC-10', custs[0], prods.slice(0, 1), at));

    await generate();
    assert.equal((await checkout('WC-11')).status, 'recovered');
    assert.equal((await checkout('WC-12')).status, 'expired');
    const rows = await reminders();
    assert.deepEqual(rows.map((s) => s.customer_id), [custs[0].id], 'only the contactable, open, available cart');
    const s = rows[0];
    assert.deepEqual([s.status, s.recommended_incentive, s.recommended_channel, s.reason_code], ['approved', 'none', 'sms', 'abandoned_checkout']);
    const m = s.reason_metadata_json;
    assert.equal(m.checkout.id, (await checkout('WC-10')).id);
    const margin = Number(prods[0].sale_price) - Number(prods[0].cost_price);
    assert.equal(Number(m.checkout.margin), margin);
    assert.equal(Number(s.expected_net_profit), Math.round((Number(m.uplift.used_uplift_pp) / 100) * margin) - Number(m.message_cost));
    assert.ok(Number(s.expected_net_profit) > 0, 'GR-06');
    assert.equal(m.uplift.objective, 'cart_recovery');
    // the same customer gets nothing else that day
    const others = await admin(async () => (await db.query(`SELECT count(*)::int AS n FROM public.smart_suggestions WHERE seller_id = $1 AND customer_id = $2
      AND suggestion_type <> 'abandoned_cart' AND status IN ('pending_approval', 'approved', 'scheduled')`, [A, custs[0].id])).rows[0].n);
    assert.equal(others, 0);
    // once per checkout
    await admin(() => db.query("UPDATE public.smart_suggestions SET status = 'executed', executed_at = now() WHERE seller_id = $1 AND suggestion_type = 'abandoned_cart'", [A]));
    await generate('2026-10-02');
    assert.equal((await reminders()).length, 1);
    // 60 days later the rows are gone
    await generate('2026-12-15');
    assert.equal((await admin(() => q1('SELECT count(*)::int AS n FROM public.abandoned_checkouts WHERE seller_id = $1', [A]))).n, 0);
  }, 'app_worker');
});

test('not profitable -> an explicit no action; execution: a cart_recovery campaign, no number or deadline, with a control group', async () => {
  await asClaims(db, JOB(A), async () => {
    const { custs, prods } = await fixtures();
    await record(cart('WC-20', custs[0], prods, await startedAt(10)));
    await admin(() => db.query('UPDATE public.messaging_settings SET cost_per_message_sms = 90000000 WHERE seller_id = $1', [A]));
    await generate();
    assert.equal((await reminders()).length, 0);
    const na = await admin(() => q1("SELECT * FROM public.smart_suggestions WHERE seller_id = $1 AND idempotency_key LIKE 'abandoned_cart:%'", [A]));
    assert.deepEqual([na.suggestion_type, na.reason_code, na.status], ['no_action', 'expected_net_profit_not_positive', 'cancelled']);
  }, 'app_worker');
  await asClaims(db, JOB(A), async () => {
    const { custs, prods } = await fixtures();
    for (const [i, c] of custs.entries()) await record(cart(`WC-3${i}`, c, prods, await startedAt(10)));
    await generate();
    const n = (await reminders()).length;
    assert.ok(n >= 1);
    const r = (await q1('SELECT public.execute_suggestions($1::date, $2::timestamptz) AS r', [SEED_ANCHOR, DISPATCH_AT])).r;
    assert.ok(r.campaigns_created > 0);
    const c = await admin(() => q1(`SELECT DISTINCT c.objective, c.message, c.incentive_type, c.control_group_pct, c.tone
      FROM public.campaigns c JOIN public.smart_suggestions s ON s.seller_id = c.seller_id AND s.campaign_id = c.id
      WHERE s.seller_id = $1 AND s.suggestion_type = 'abandoned_cart'`, [A]));
    assert.deepEqual([c.objective, c.incentive_type, c.control_group_pct, c.tone], ['cart_recovery', 'none', 20, 'transparent']);
    assert.doesNotMatch(c.message, /[0-9۰-۹]/, 'GR-05: no number, no deadline');
    assert.deepEqual(await admin(async () => (await q1('SELECT app.message_claims($1) AS r', [c.message])).r), []);
  }, 'app_worker');
});

test('report: counts per state for the signed-in seller only', async () => {
  await asClaims(db, JOB(A), async () => {
    const { custs, prods } = await fixtures();
    const at = await startedAt(30);
    await record(cart('WC-40', custs[0], prods, at));
    await record(cart('WC-41', custs[1], prods, at, { payment_failed: true }));
    await admin(() => db.query(`INSERT INTO public.invoices (seller_id, customer_id, order_number, status, subtotal, total_amount, net_profit, purchased_at)
      VALUES ($1, $2, 'WC-41-PAID', 'completed', 1, 1, 0, $3::timestamptz + interval '1 hour')`, [A, custs[1].id, at]));
    await generate();
    const report = async (seller) => {
      await db.query("SELECT set_config('request.jwt.claims', $1, true)", [JSON.stringify(ownerOf(seller))]);
      return asRole(db, 'authenticated', async () => (await q1('SELECT public.abandoned_checkout_report($1::date, 30) AS r', [SEED_ANCHOR])).r, 'app_worker');
    };
    const r = await report(A);
    assert.deepEqual([r.checkouts, r.recovered, r.open, r.payment_failed], [2, 1, 1, 1]);
    assert.equal(Number(r.recovered_value), Number(cart('x', custs[1], prods, at).total_amount));
    assert.equal((await report(B)).checkouts, 0);
  }, 'app_worker');
});
