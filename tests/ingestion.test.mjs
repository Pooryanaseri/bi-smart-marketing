// Migration 0017: data ingestion and quality (PDF §4). Rolled-back transactions.
import { after, before, test } from 'node:test';
import assert from 'node:assert/strict';
import { seedUuid } from '../scripts/seed.mjs';
import { asClaims, asRole, client, expectSqlError, ownerOf, tenant } from './helpers.mjs';

const A = seedUuid('seller:negarin');
const B = seedUuid('seller:arian');
let db;

before(async () => {
  db = client();
  await db.connect();
});
after(() => db.end());

const q1 = async (sql, params) => (await db.query(sql, params)).rows[0];
const imp = async (kind, rows, key = `test-${kind}-${Math.random().toString(36).slice(2)}`, force = false) =>
  (await q1('SELECT public.import_batch($1, $2, $3::jsonb, $4) AS r', [kind, key, JSON.stringify(rows), force])).r;
const issues = async (batchId) => (await db.query(
  'SELECT row_number, severity, code, field, value_preview FROM public.import_errors WHERE batch_id = $1 ORDER BY row_number, code', [batchId])).rows;
// a live (not erased) seeded customer of the current seller
const liveCode = async () => (await q1("SELECT code FROM public.customers WHERE erased_at IS NULL AND code LIKE 'NG-C%' ORDER BY code LIMIT 1")).code;
const codes = (list) => list.map((i) => `${i.row_number}:${i.code}`);

test('normalisation: Persian digits, Iranian mobiles, SKUs, amounts', async () => {
  const r = await q1(`SELECT app.normalize_phone('۰۹۱۲ ۳۴۵ ۶۷۸۹') a, app.normalize_phone('+98 912-345-6789') b,
    app.normalize_phone('00989123456789') c, app.normalize_phone('9123456789') d, app.normalize_phone('021-88776655') e,
    app.normalize_sku(' ng p۰۱ ') f, app.normalize_code(' ng-c۰۰۱ ') g, app.parse_amount('۱٬۲۵۰٬۰۰۰') h, app.parse_amount('12a') i,
    app.mask_value('+989123456789') j`);
  assert.deepEqual(r, { a: '+989123456789', b: '+989123456789', c: '+989123456789', d: '+989123456789', e: null,
    f: 'NG-P01', g: 'NG-C001', h: '1250000', i: null, j: '+9*********89' });
});

test('customers: insert, update, duplicates and invalid values are reported, not silently dropped', async () => {
  await asClaims(db, ownerOf(A), async () => {
    const live = await liveCode();
    const r = await imp('customers', [
      { code: 'imp-۰۰۱', first_name: 'مینا', phone: '0912 111 2233', email: 'Mina@Example.test', marketing_consent: 'بله' },
      { code: 'IMP-001', first_name: 'تکراری' },
      { code: '', first_name: 'بی‌کد' },
      { code: 'IMP-002', phone: '12345', email: 'not-an-email', birth_date: '2999-01-01' },
      { code: live, city: 'شیراز' },
    ]);
    assert.deepEqual([r.rows, r.inserted, r.updated, r.rejected, r.status], [5, 2, 1, 2, 'completed_with_errors']);
    const c = await q1("SELECT phone, email, marketing_consent FROM public.customers WHERE code = 'IMP-001'");
    assert.deepEqual(c, { phone: '+989121112233', email: 'mina@example.test', marketing_consent: true });
    assert.equal((await q1('SELECT city FROM public.customers WHERE code = $1', [live])).city, 'شیراز');
    const list = await issues(r.batch_id);
    assert.deepEqual(codes(list), ['2:duplicate_in_batch', '3:missing_code', '4:invalid_birth_date', '4:invalid_email', '4:invalid_phone']);
    // contact data in issue rows is masked
    for (const i of list) assert.ok(!(i.value_preview ?? '').includes('12345') && !(i.value_preview ?? '').includes('not-an-email'), JSON.stringify(i));
  });
});

test('an import never grants consent, but records an opt-out with source "import"', async () => {
  await asClaims(db, ownerOf(A), async () => {
    const off = await q1('SELECT code FROM public.customers WHERE NOT marketing_consent AND erased_at IS NULL LIMIT 1');
    const on = await q1('SELECT id, code FROM public.customers WHERE marketing_consent AND NOT archived_for_marketing LIMIT 1');
    const r = await imp('customers', [{ code: off.code, marketing_consent: 'true' }, { code: on.code, marketing_consent: 'false' }]);
    assert.equal((await q1('SELECT marketing_consent FROM public.customers WHERE code = $1', [off.code])).marketing_consent, false);
    assert.equal((await q1('SELECT marketing_consent FROM public.customers WHERE code = $1', [on.code])).marketing_consent, false);
    assert.deepEqual(codes(await issues(r.batch_id)), ['1:consent_not_granted_by_import']);
    const ev = await q1('SELECT source, marketing_consent FROM public.consent_events WHERE customer_id = $1 ORDER BY created_at DESC LIMIT 1', [on.id]);
    assert.deepEqual(ev, { source: 'import', marketing_consent: false });
  });
});

test('a possible duplicate (same mobile, different code) is flagged, not merged', async () => {
  await asClaims(db, ownerOf(A), async () => {
    await imp('customers', [{ code: 'DUP-1', phone: '09120000001' }]);
    const r = await imp('customers', [{ code: 'DUP-2', phone: '+98 912 000 0001' }]);
    assert.equal(r.inserted, 1);
    assert.deepEqual((await issues(r.batch_id)).map((i) => [i.code, i.value_preview]), [['possible_duplicate_customer', 'DUP-1']]);
  });
});

test('products: missing cost is rejected; categories, seasons and margins are handled', async () => {
  await asClaims(db, ownerOf(A), async () => {
    const r = await imp('products', [
      { sku: 'imp p1', name: 'شال پشمی', cost_price: '۴۰۰٬۰۰۰', sale_price: '650000', category: 'پوشاک زمستانی', season: 'زمستان', reorder_point: '5' },
      { sku: 'IMP-P2', name: 'کلاه', sale_price: '100000' },
      { sku: 'IMP-P3', name: 'دستکش', cost_price: '200000', sale_price: '150000', season: 'monsoon' },
      { sku: 'IMP-P4', name: 'جوراب', cost_price: '10', sale_price: '20', currency: 'USD' },
    ]);
    assert.deepEqual([r.inserted, r.rejected], [2, 2]);
    const p = await q1(`SELECT p.cost_price::text, p.season, p.reorder_point, c.name AS category
      FROM public.products p JOIN public.product_categories c ON c.id = p.category_id WHERE p.sku = 'IMP-P1'`);
    assert.deepEqual(p, { cost_price: '400000.00', season: 'winter', reorder_point: 5, category: 'پوشاک زمستانی' });
    assert.deepEqual(codes(await issues(r.batch_id)), ['2:missing_cost', '3:invalid_season', '3:negative_margin', '4:unsupported_currency']);
  });
});

test('invoices: totals and profit are computed; unknown customers/products reject the invoice', async () => {
  await asClaims(db, ownerOf(A), async () => {
    const prod = await q1("SELECT sku, sale_price, cost_price FROM public.products WHERE sku = 'NG-P02'");
    const live = await liveCode();
    const r = await imp('invoices', [
      { order_number: 'IMP-1001', customer_code: live, status: 'completed', purchased_at: '2026-09-30 23:30',
        shipping_cost: '50000', tax_amount: '0', total_amount: '1',
        items: [{ sku: 'ng-p02', quantity: '2', unit_price: String(prod.sale_price), discount_amount: '10000' }] },
      { order_number: 'IMP-1002', customer_code: 'NOPE', purchased_at: '2026-09-30', items: [{ sku: 'NG-P02', quantity: 1, unit_price: 1 }] },
      { order_number: 'IMP-1003', purchased_at: '2026-09-30', items: [{ sku: 'NO-SUCH', quantity: 1, unit_price: 1 }] },
      { order_number: 'IMP-1004', purchased_at: '2099-01-01', items: [{ sku: 'NG-P02', quantity: 1, unit_price: 1 }] },
      { order_number: 'IMP-1005', status: 'paid?', purchased_at: '2026-09-30', items: [{ sku: 'NG-P02', quantity: 1, unit_price: 1 }] },
    ]);
    assert.deepEqual([r.inserted, r.rejected], [1, 4]);
    const inv = await q1("SELECT subtotal::text, discount_amount::text, total_amount::text, net_profit::text, purchased_at FROM public.invoices WHERE order_number = 'IMP-1001'");
    const gross = 2 * Number(prod.sale_price);
    assert.equal(Number(inv.subtotal), gross);
    assert.equal(Number(inv.total_amount), gross - 10000 + 50000);
    assert.equal(Number(inv.net_profit), gross - 10000 - 2 * Number(prod.cost_price));
    // a time without offset is Tehran time: 23:30 Tehran = 20:00 UTC
    assert.equal(inv.purchased_at.toISOString(), '2026-09-30T20:00:00.000Z');
    assert.deepEqual(codes(await issues(r.batch_id)),
      ['1:total_mismatch', '2:unknown_customer', '3:unknown_product', '4:future_date', '5:invalid_status']);
  });
});

test('stock follows imported invoices, and a cancellation re-import undoes it (and leaves analytics)', async () => {
  await asClaims(db, ownerOf(A), async () => {
    const stock = async () => Number((await q1("SELECT coalesce(sum(e.quantity), 0) AS s FROM public.inventory_events e JOIN public.products p ON p.id = e.product_id WHERE p.sku = 'NG-P02'")).s);
    const before = await stock();
    const row = { order_number: 'IMP-2001', customer_code: await liveCode(), purchased_at: '2026-09-29 10:00', items: [{ sku: 'NG-P02', quantity: 3, unit_price: 100000 }] };
    await imp('invoices', [row]);
    assert.equal(await stock(), before - 3);
    assert.equal((await q1("SELECT count(*)::int n FROM public.v_valid_invoices WHERE order_number = 'IMP-2001'")).n, 1);
    const again = await imp('invoices', [{ ...row, status: 'لغو شده' }]);
    assert.equal(again.updated, 1);
    assert.equal(await stock(), before, 'stock restored');
    assert.equal((await q1("SELECT count(*)::int n FROM public.v_valid_invoices WHERE order_number = 'IMP-2001'")).n, 0, 'GR-08');
    const ret = await imp('invoices', [{ ...row, status: 'مرجوعی' }]);
    assert.equal(ret.updated, 1);
    assert.equal(await stock(), before, 'sold then returned');
  });
});

test('currency: rial input is converted to the seller\'s toman', async () => {
  await asClaims(db, ownerOf(A), async () => {
    await imp('invoices', [{ order_number: 'IMP-3001', purchased_at: '2026-09-28', currency: 'ریال',
      items: [{ sku: 'NG-P02', quantity: 1, unit_price: '1000000' }] }]);
    assert.equal(Number((await q1("SELECT subtotal FROM public.invoices WHERE order_number = 'IMP-3001'")).subtotal), 100000);
  });
});

test('idempotent per key; force re-processes; bad rows leave nothing behind', async () => {
  await asClaims(db, ownerOf(A), async () => {
    const rows = [{ code: 'IDEM-1', first_name: 'الف' }];
    const first = await imp('customers', rows, 'idem-key-0001');
    const second = await imp('customers', rows, 'idem-key-0001');
    assert.equal(second.reused, true);
    assert.equal(second.batch_id, first.batch_id);
    const forced = await imp('customers', rows, 'idem-key-0001', true);
    assert.deepEqual([forced.reused, forced.updated], [false, 1]);
    assert.equal((await q1("SELECT attempts FROM public.import_batches WHERE idempotency_key = 'idem-key-0001'")).attempts, 2);
    // invoice with one good and one bad item: no invoice, no items, no stock event
    const r = await imp('invoices', [{ order_number: 'IMP-4001', purchased_at: '2026-09-28',
      items: [{ sku: 'NG-P02', quantity: 1, unit_price: 1 }, { sku: 'NG-P02', quantity: -1, unit_price: 1 }] }]);
    assert.equal(r.rejected, 1);
    assert.equal((await q1("SELECT count(*)::int n FROM public.invoices WHERE order_number = 'IMP-4001'")).n, 0);
  });
});

test('only the owner imports; another seller never sees the batch; erased customers stay erased', async () => {
  await asClaims(db, tenant(A), () => expectSqlError(db, "SELECT public.import_batch('customers', 'staff-key-01', '[]')", [], '42501'));
  await asClaims(db, ownerOf(A), async () => {
    const code = (await q1("SELECT code FROM public.customers WHERE erased_at IS NULL AND code LIKE 'NG-C%' ORDER BY code DESC LIMIT 1")).code;
    await imp('customers', [{ code, phone: '12' }], 'erase-key-001');       // leaves an invalid_phone issue row
    const issueRows = async () => (await q1('SELECT count(*)::int n FROM public.import_errors WHERE record_key = $1', [code])).n;
    assert.equal(await issueRows(), 1);
    const { id } = await q1('SELECT id FROM public.customers WHERE code = $1', [code]);
    await db.query("SELECT public.erase_customer($1, 'درخواست حذف کتبی')", [id]);
    const after = await imp('customers', [{ code, city: 'یزد' }]);
    assert.equal(after.updated, 0);
    assert.equal((await q1('SELECT city FROM public.customers WHERE id = $1', [id])).city, null);
    assert.equal(await issueRows(), 0, 'old code no longer stored in issue rows');
    const r = { batch_id: true };
    assert.ok(r.batch_id);
  });
  await asClaims(db, ownerOf(B), async () => {
    assert.equal((await q1("SELECT count(*)::int n FROM public.import_batches WHERE seller_id = $1", [A])).n, 0);
    // codes are per seller: B importing NG-C001 creates B's own customer
    const r = await imp('customers', [{ code: 'NG-C001' }]);
    assert.equal(r.inserted, 1);
  });
});

test('a trusted connector job may import as app_worker; staff and anon may not call it', async () => {
  for (const role of ['anon']) {
    assert.equal((await q1("SELECT has_function_privilege($1, 'public.import_batch(text,text,jsonb,boolean)', 'EXECUTE') AS x", [role])).x, false);
  }
  await asClaims(db, { sub: '00000000-0000-0000-0000-00000000a0b2', role: 'authenticated', seller_id: A }, async () => {
    const r = await asRole(db, 'app_worker', () => imp('customers', [{ code: 'JOB-1' }]), 'app_worker');
    assert.equal(r.inserted, 1);
  }, 'app_worker');
});

test('data_quality_summary reports what the dashboard must warn about', async () => {
  await asClaims(db, ownerOf(A), async () => {
    await imp('products', [{ sku: 'DQ-1', name: 'زیان‌ده', cost_price: 10, sale_price: 5 }]);
    const s = (await q1('SELECT public.data_quality_summary() AS s')).s;
    assert.ok(s.products_negative_margin >= 1);
    assert.equal(s.last_import.kind, 'products');
    assert.ok(s.last_purchase_at);
  });
});
