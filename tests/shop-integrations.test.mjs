// Migration 0055 + item 18: shop order webhooks and the generic SMS provider.
// Database parts run in rolled-back transactions on the dev database.
import { after, before, test } from 'node:test';
import assert from 'node:assert/strict';
import { createHmac } from 'node:crypto';
import { seedUuid } from '../scripts/seed.mjs';
import { asClaims, asRole, client, expectSqlError, ownerOf, tenant } from './helpers.mjs';
import { mapGeneric, mapShopEvent, mapWooOrder, normalizeMobile } from '../scripts/lib/shop-mapping.mjs';
import { runSeller } from '../scripts/jobs/process-shop-events.mjs';
import { deliveryId, shopWebhookSecret, verifyShopSignature } from '../src/lib/shop-webhook.mjs';
import { httpProvider } from '../scripts/lib/sms-providers.mjs';

const A = seedUuid('seller:negarin');
const B = seedUuid('seller:arian');
const MASTER = 'm'.repeat(40);
let db;
before(async () => { db = client(); await db.connect(); });
after(() => db.end());
const q1 = async (sql, params) => (await db.query(sql, params)).rows[0];
const H = (o) => ({ get: (k) => o[k.toLowerCase()] ?? null });

const woo = (over = {}) => ({
  id: 9001, number: '9001', status: 'completed', customer_id: 0, currency: 'IRT',
  billing: { first_name: 'نمونه', last_name: 'آزمایشی', phone: '+98 912 000 1122', email: 'x@example.ir', city: 'تهران' },
  date_created_gmt: '2026-10-01T09:00:00', date_paid_gmt: '2026-10-01T09:05:00',
  shipping_total: '30000', total_tax: '0', total: '0', line_items: [], ...over,
});

test('woo mapping: final statuses only, Iranian mobile, line discount, no consent fields', () => {
  assert.equal(normalizeMobile('۰۹۱۲ ۰۰۰ ۱۱۲۲'), '09120001122');
  assert.equal(normalizeMobile('00989120001122'), '09120001122');
  assert.equal(normalizeMobile('021-1234'), null);
  for (const [s, want] of [['completed', 'completed'], ['cancelled', 'cancelled'], ['failed', 'cancelled'], ['refunded', 'returned']]) {
    assert.equal(mapWooOrder(woo({ status: s })).invoice.status, want);
  }
  for (const s of ['pending', 'processing', 'on-hold']) assert.deepEqual(mapWooOrder(woo({ status: s })), { skip: `status_${s}` });
  const m = mapWooOrder(woo({ customer_id: 42, line_items: [{ sku: 'A1', quantity: 2, subtotal: '200000', total: '180000' }] }));
  assert.equal(m.customer.code, 'WC-42');
  assert.equal(m.invoice.purchased_at, '2026-10-01T09:05:00Z', 'paid time in UTC');
  assert.deepEqual(m.invoice.items, [{ sku: 'A1', quantity: 2, unit_price: 100000, discount_amount: 20000 }]);
  assert.ok(!('marketing_consent' in m.customer) && !('consent_sms' in m.customer));
  assert.equal(mapWooOrder(woo()).customer.code, 'WC-P09120001122', 'guest: code from the mobile');
  assert.equal(mapWooOrder(woo({ billing: {} })).customer, null, 'guest without a mobile: invoice without customer');
  assert.deepEqual(Object.keys(mapGeneric({ customers: [{ code: 'g1', consent_sms: true, marketing_consent: 'yes' }] }).customers[0]), ['code']);
  assert.deepEqual(mapShopEvent('generic', {}), { skip: 'empty' });
});

test('webhook signing: derived per connection and version; woo base64 and generic sha256=hex; delivery id', () => {
  assert.throws(() => shopWebhookSecret('short', 'x', 1));
  const s1 = shopWebhookSecret(MASTER, 'id-1', 1);
  assert.notEqual(s1, shopWebhookSecret(MASTER, 'id-1', 2), 'rotation changes the key');
  assert.notEqual(s1, shopWebhookSecret(MASTER, 'id-2', 1));
  const body = '{"id":1}';
  const b64 = createHmac('sha256', s1).update(body).digest('base64');
  assert.ok(verifyShopSignature('woocommerce', body, H({ 'x-wc-webhook-signature': b64 }), s1));
  assert.ok(!verifyShopSignature('woocommerce', `${body} `, H({ 'x-wc-webhook-signature': b64 }), s1), 'body changed');
  assert.ok(!verifyShopSignature('woocommerce', body, H({}), s1));
  const hex = `sha256=${createHmac('sha256', s1).update(body).digest('hex')}`;
  assert.ok(verifyShopSignature('generic', body, H({ 'x-signature': hex }), s1));
  assert.ok(!verifyShopSignature('generic', body, H({ 'x-signature': hex }), shopWebhookSecret(MASTER, 'id-1', 2)), 'old key after rotation');
  assert.equal(deliveryId('woocommerce', body, H({ 'x-wc-webhook-delivery-id': 'abc-1' })), 'abc-1');
  assert.match(deliveryId('generic', body, H({ 'x-delivery-id': 'bad id with spaces' })), /^sha256:[0-9a-f]{64}$/);
});

/** runSeller commits per step; inside a test the steps become savepoints of the rolled-back transaction. */
const savepointClient = (c) => ({
  query: (sql, p) => (sql === 'BEGIN' ? c.query('SAVEPOINT job') : sql === 'COMMIT' ? c.query('RELEASE SAVEPOINT job')
    : sql === 'ROLLBACK' ? c.query('ROLLBACK TO SAVEPOINT job') : c.query(sql, p)),
});

test('shop events: owner-only setup, off by default, queue once per delivery, import via import_batch without consent, payload dropped, tenant isolation', async () => {
  await asClaims(db, ownerOf(A), async () => {
    const sku = (await q1('SELECT sku, sale_price::float8 AS price FROM public.products WHERE is_active ORDER BY sku LIMIT 1'));
    const id = (await q1('SELECT public.create_shop_integration($1, $2) AS id', ['woocommerce', 'سایت آزمایشی'])).id;
    const pub = (sql, p) => asRole(db, 'app_public_actions', () => db.query(sql, p), 'authenticated');
    const order = woo({ line_items: [{ sku: sku.sku, quantity: 1, subtotal: String(sku.price), total: String(sku.price) }], total: String(sku.price + 30000) });

    assert.equal((await pub('SELECT * FROM public.shop_integration_for_webhook($1)', [id])).rowCount, 0, 'disabled: invisible to the webhook');
    assert.equal((await pub('SELECT public.receive_shop_event($1, $2, $3) AS s', [id, 'd1', order])).rows[0].s, 'disabled');
    await db.query('SELECT public.set_shop_integration($1, true)', [id]);
    assert.equal((await pub('SELECT secret_version FROM public.shop_integration_for_webhook($1)', [id])).rows[0].secret_version, 1);
    assert.equal((await pub('SELECT public.receive_shop_event($1, $2, $3) AS s', [id, 'd1', order])).rows[0].s, 'queued');
    assert.equal((await pub('SELECT public.receive_shop_event($1, $2, $3) AS s', [id, 'd1', order])).rows[0].s, 'duplicate', 'same delivery id');
    assert.equal((await pub('SELECT public.receive_shop_event($1, $2, $3) AS s', [id, 'd2', woo({ status: 'processing' })])).rows[0].s, 'queued');
    assert.equal((await pub('SELECT public.receive_shop_event($1, $2, $3) AS s', [id, 'd3', woo({ number: '9002', line_items: [{ sku: 'NO-SUCH-SKU', quantity: 1, subtotal: '1000', total: '1000' }] })])).rows[0].s, 'queued');
    await db.query('SET LOCAL ROLE app_public_actions');
    await expectSqlError(db, 'SELECT * FROM public.shop_events', [], '42501');   // the webhook role reads nothing
    await expectSqlError(db, 'SELECT * FROM public.shop_integrations', [], '42501');
    await db.query('SET LOCAL ROLE authenticated');
    await expectSqlError(db, 'SELECT * FROM public.claim_shop_events(10)', [], '42501');   // users cannot claim
    await db.query('SET LOCAL ROLE authenticated');

    const totals = await runSeller(savepointClient(db), A);
    await db.query('SET LOCAL ROLE authenticated');
    await db.query("SELECT set_config('request.jwt.claims', $1, true)", [JSON.stringify(ownerOf(A))]);
    assert.deepEqual(totals, { processed: 2, skipped: 1, failed: 0, rejected_rows: 1 });

    const ev = (await db.query('SELECT delivery_id, status, payload, result FROM public.shop_events ORDER BY delivery_id')).rows;
    assert.deepEqual(ev.map((e) => e.status), ['processed', 'skipped', 'processed']);
    assert.ok(ev.every((e) => e.payload.removed_after_processing), 'no names or phones kept');
    assert.equal(ev[1].result.reason, 'status_processing');
    assert.equal(ev[2].result.invoices.rejected, 1, 'unknown SKU: rejected and reported, not guessed');
    const inv = await q1("SELECT i.status, i.total_amount::float8 AS total, c.code, c.consent_sms, c.marketing_consent FROM public.invoices i JOIN public.customers c ON c.id = i.customer_id WHERE i.order_number = 'WC-9001'");
    assert.deepEqual([inv.status, inv.total, inv.code, inv.consent_sms, inv.marketing_consent], ['completed', sku.price + 30000, 'WC-P09120001122', false, false]);
    assert.equal((await q1("SELECT count(*)::int AS n FROM public.v_valid_invoices WHERE order_number = 'WC-9001'")).n, 1);
    assert.equal((await runSeller(savepointClient(db), A)).processed, 0, 'nothing twice');
    await db.query('SET LOCAL ROLE authenticated');
    await db.query("SELECT set_config('request.jwt.claims', $1, true)", [JSON.stringify(ownerOf(A))]);

    const r = (await db.query('SELECT public.set_shop_integration($1, false, true) AS r', [id])).rows[0].r;
    assert.deepEqual([r.enabled, r.secret_version], [false, 2]);
    await db.query("SELECT set_config('request.jwt.claims', $1, true)", [JSON.stringify(tenant(A))]);
    assert.equal((await db.query('SELECT 1 FROM public.shop_events')).rowCount, 0, 'staff do not see raw events');
    await expectSqlError(db, 'SELECT public.create_shop_integration($1, $2)', ['generic', 'کارمند'], '42501');
    await expectSqlError(db, 'SELECT public.set_shop_integration($1, true)', [id], '42501');
    await db.query("SELECT set_config('request.jwt.claims', $1, true)", [JSON.stringify(ownerOf(B))]);
    assert.equal((await db.query('SELECT 1 FROM public.shop_integrations')).rowCount, 0, 'other seller sees nothing');
    await expectSqlError(db, 'SELECT public.set_shop_integration($1, true)', [id], 'P0002');
  });
});

test('http SMS provider: JSON-escaped template, id path, ok check, https only, no secret in errors', async () => {
  const calls = [];
  const fetchOk = async (url, init) => { calls.push({ url, init }); return { ok: true, status: 200, json: async () => ({ result: { status: 'ok', id: 77 } }) }; };
  const cfg = { url: 'https://panel.example.ir/send', bodyTemplate: '{"to":"{to}","msg":"{text}","ref":"{id}","line":"{from}"}',
    authHeader: 'Authorization', authValue: 'Bearer SECRET-XYZ', idPath: 'result.id', okPath: 'result.status', okValue: 'ok', sender: '3000' };
  const p = httpProvider({ ...cfg, fetchImpl: fetchOk });
  const r = await p.send({ to: '09120001122', text: 'سلام "دوست"\nخط دوم', idempotencyKey: 'k1' });
  assert.deepEqual(r, { ok: true, providerMessageId: '77' });
  assert.deepEqual(JSON.parse(calls[0].init.body), { to: '09120001122', msg: 'سلام "دوست"\nخط دوم', ref: 'k1', line: '3000' });
  assert.equal(calls[0].init.headers.Authorization, 'Bearer SECRET-XYZ');
  const bad = httpProvider({ ...cfg, fetchImpl: async () => ({ ok: true, status: 200, json: async () => ({ result: { status: 'err' } }) }) });
  const e = await bad.send({ to: '09120001122', text: 'متن محرمانه', idempotencyKey: 'k2' });
  assert.equal(e.ok, false);
  assert.ok(!e.error.includes('SECRET') && !e.error.includes('محرمانه'), e.error);
  const thrown = await httpProvider({ ...cfg, fetchImpl: async () => { throw new Error('ECONNREFUSED'); } }).send({ to: '0912', text: 't', idempotencyKey: 'k3' });
  assert.deepEqual(thrown, { ok: false, error: 'http: ECONNREFUSED' });
  assert.throws(() => httpProvider({ ...cfg, url: 'http://panel.example.ir/send' }), /https/);
  assert.throws(() => httpProvider({ ...cfg, bodyTemplate: '{"to":"{to}"}' }), /\{text\}/);
  assert.throws(() => httpProvider({ ...cfg, idPath: '' }), /ID_PATH/);
});
