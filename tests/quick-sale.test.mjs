// Migration 0117: a sale from the phone — the customer by phone, consent only when ticked, then the ordinary
// accounting sale (invoice, stock, ledger, idempotency). Rolled back on the dev database.
import { after, before, test } from 'node:test';
import assert from 'node:assert/strict';
import { randomUUID } from 'node:crypto';
import { seedUuid } from '../scripts/seed.mjs';
import { asClaims, client, expectSqlError, ownerOf, tenant } from './helpers.mjs';

const A = seedUuid('seller:negarin');
let db;
before(async () => { db = client(); await db.connect(); });
after(() => db.end());
const q1 = async (sql, params) => (await db.query(sql, params)).rows[0];
const sale = async (p) => (await q1('SELECT public.quick_sale($1) AS r', [JSON.stringify({ idempotency_key: randomUUID(), ...p })])).r;
const PHONE = '09129990011';

test('owner adds a product with today\'s stock; staff cannot; the same name twice is refused', async () => {
  await asClaims(db, ownerOf(A), async () => {
    const id = (await q1("SELECT public.quick_product('شال نخی آزمایشی', 450000, 280000, 7, $1) AS id", [randomUUID()])).id;
    const p = await q1('SELECT sku, sale_price::int AS sale, cost_price::int AS cost FROM public.products WHERE id = $1', [id]);
    assert.match(p.sku, /^Q-[0-9A-F]{8}$/);
    assert.deepEqual([p.sale, p.cost], [450000, 280000]);
    assert.equal(Number((await q1("SELECT coalesce(sum(quantity), 0) AS n FROM public.inventory_events WHERE product_id = $1", [id])).n), 7);
    await expectSqlError(db, "SELECT public.quick_product('شال نخی آزمایشی', 1, 1, NULL, 'k')", [], '23505');
    await expectSqlError(db, "SELECT public.quick_product('x', 0, 1, NULL, 'k')", [], '22023');
  });
  await asClaims(db, tenant(A), () => expectSqlError(db, "SELECT public.quick_product('کالای کارمند', 10, 5, NULL, 'k')", [], '42501'));
});

test('a sale by phone: new customer with channel and consent, the next sale finds them, a double tap records once', async () => {
  await asClaims(db, tenant(A), async () => {
    const pr = await q1('SELECT id, sale_price::int AS price FROM public.products WHERE is_active ORDER BY sku LIMIT 1');
    const key = randomUUID();
    const r1 = await sale({ idempotency_key: key, phone: '۰۹۱۲ ۹۹۹ ۰۰۱۱', name: 'مهسا', channel: 'instagram', consent_sms: true, pay: 'bank',
      items: [{ product_id: pr.id, quantity: 2 }] });
    assert.equal(r1.new_customer, true);
    assert.equal(Number(r1.total), 2 * pr.price);
    assert.equal(Number(r1.due), 0);
    const c = await q1('SELECT first_name, phone_norm, acquisition_channel, consent_sms, marketing_consent FROM public.customers WHERE id = $1', [r1.customer_id]);
    assert.deepEqual(c, { first_name: 'مهسا', phone_norm: (await q1('SELECT app.normalize_phone($1) AS p', [PHONE])).p, acquisition_channel: 'instagram', consent_sms: true, marketing_consent: true });
    assert.ok((await q1("SELECT count(*)::int AS n FROM public.consent_events WHERE customer_id = $1", [r1.customer_id])).n >= 1);
    const again = (await q1('SELECT public.quick_sale($1) AS r', [JSON.stringify({ idempotency_key: key, phone: PHONE, items: [{ product_id: pr.id, quantity: 2 }] })])).r;
    assert.equal(again.reused, true);
    assert.equal(again.invoice_id, r1.invoice_id);
    // the next visit: same customer; consent left alone when the box is empty
    const r2 = await sale({ phone: PHONE, items: [{ product_id: pr.id, quantity: 1, unit_price: 1000 }], discount_amount: 100 });
    assert.equal(r2.new_customer, false);
    assert.equal(r2.customer_id, r1.customer_id);
    assert.equal(Number(r2.total), 900);
    assert.equal((await q1('SELECT consent_sms FROM public.customers WHERE id = $1', [r1.customer_id])).consent_sms, true);
    // a known customer without consent: a tick at the till does not grant it (owner + evidence only)
    const known = await sale({ phone: '09129990022', items: [{ product_id: pr.id, quantity: 1 }] });
    assert.equal((await q1('SELECT consent_sms FROM public.customers WHERE id = $1', [known.customer_id])).consent_sms, false);
    const ticked = await sale({ phone: '09129990022', consent_sms: true, items: [{ product_id: pr.id, quantity: 1 }] });
    assert.equal(ticked.consent_needs_owner, true);
    assert.equal((await q1('SELECT consent_sms FROM public.customers WHERE id = $1', [known.customer_id])).consent_sms, false);
    // it is a valid invoice the analyses read
    assert.equal((await q1('SELECT count(*)::int AS n FROM public.v_valid_invoices WHERE customer_id = $1', [r1.customer_id])).n, 2);
    // on account: owed by the customer
    const r3 = await sale({ phone: PHONE, pay: 'credit', items: [{ product_id: pr.id, quantity: 1 }] });
    assert.equal(Number(r3.due), pr.price);
    // walk-in without a phone: allowed, paid; on account it needs the phone; a broken phone is refused
    assert.equal((await sale({ items: [{ product_id: pr.id, quantity: 1 }] })).customer_id, null);
    await expectSqlError(db, 'SELECT public.quick_sale($1)', [JSON.stringify({ idempotency_key: randomUUID(), pay: 'credit', items: [{ product_id: pr.id, quantity: 1 }] })], '22023');
    await expectSqlError(db, 'SELECT public.quick_sale($1)', [JSON.stringify({ idempotency_key: randomUUID(), phone: '123', items: [{ product_id: pr.id, quantity: 1 }] })], '22023');
    await expectSqlError(db, 'SELECT public.quick_sale($1)', [JSON.stringify({ idempotency_key: randomUUID(), pay: 'gold', items: [{ product_id: pr.id, quantity: 1 }] })], '22023');
  });
});
