// Migration 0118: what a Moadian filing needs, kept with the sales — owner only, audited, valid invoices only (GR-08).
import { after, before, test } from 'node:test';
import assert from 'node:assert/strict';
import { seedUuid } from '../scripts/seed.mjs';
import { jalaliMonthRange as monthRange } from '../src/lib/jalali.mjs';
import { asClaims, client, expectSqlError, ownerOf, tenant } from './helpers.mjs';

const A = seedUuid('seller:negarin');
let db;
before(async () => { db = client(); await db.connect(); });
after(() => db.end());
const q1 = async (sql, params) => (await db.query(sql, params)).rows[0];

test('the store\'s tax identity: owner only, checked, audited', async () => {
  await asClaims(db, ownerOf(A), async () => {
    await db.query(`SELECT public.set_tax_profile('{"economic_code":"41111111111","national_id":"10101010101","memory_id":"A1B2C3","vat_rate":10}')`);
    assert.deepEqual(await q1('SELECT economic_code, memory_id, vat_rate::int AS vat FROM public.seller_tax_profiles'), { economic_code: '41111111111', memory_id: 'A1B2C3', vat: 10 });
    assert.equal((await q1("SELECT count(*)::int AS n FROM public.audit_log WHERE action = 'tax.profile_set'")).n >= 1, true);
    await expectSqlError(db, `SELECT public.set_tax_profile('{"economic_code":"12"}')`, [], '23514');
    await expectSqlError(db, `SELECT public.set_tax_profile('{"vat_rate":50}')`, [], '23514');
  });
  await asClaims(db, tenant(A), async () => {
    await expectSqlError(db, `SELECT public.set_tax_profile('{"vat_rate":9}')`, [], '42501');
    assert.equal((await db.query('SELECT 1 FROM public.seller_tax_profiles')).rowCount, 0);   // staff do not see it
    await expectSqlError(db, "SELECT * FROM public.tax_invoice_lines('2026-01-01', '2026-12-31')", [], '42501');
  });
});

test('invoice lines: valid invoices only, buyer type from the customer\'s tax id, what is missing per line', async () => {
  await asClaims(db, ownerOf(A), async () => {
    const all = (await db.query("SELECT * FROM public.tax_invoice_lines('2025-10-01', '2026-10-01')")).rows;
    assert.ok(all.length > 0);
    const valid = await q1("SELECT count(*)::int AS n FROM public.v_valid_invoices WHERE purchased_at >= app.day_start('2025-10-01') AND purchased_at < app.day_start('2026-10-02')");
    assert.equal(new Set(all.map((l) => l.invoice_id)).size, valid.n);
    const invalid = await q1("SELECT count(*)::int AS n FROM public.invoices WHERE id = ANY($1) AND status IN ('cancelled', 'fraudulent', 'invalid')", [all.map((l) => l.invoice_id)]);
    assert.equal(invalid.n, 0);
    assert.ok((await q1("SELECT count(*)::int AS n FROM public.invoices WHERE status IN ('cancelled', 'fraudulent', 'invalid')")).n > 0, 'the seed has invalid invoices to leave out');
    assert.ok(all.every((l) => l.buyer_type === 2 && l.missing.includes('sstid') && l.missing.includes('vat_rate')));
    // a product id, a store rate and a buyer's id fill the gaps
    const line = all.find((l) => l.invoice_id);
    const inv = await q1('SELECT customer_id FROM public.invoices WHERE id = $1', [line.invoice_id]);
    const prod = await q1('SELECT ii.product_id FROM public.invoice_items ii WHERE ii.invoice_id = $1 LIMIT 1', [line.invoice_id]);
    await db.query(`SELECT public.set_tax_profile('{"vat_rate":10}')`);
    await db.query("SELECT public.set_product_tax($1, '2710000000001', NULL)", [prod.product_id]);
    if (inv.customer_id) await db.query("SELECT public.set_customer_tax_id($1, '0012345678')", [inv.customer_id]);
    const after1 = (await db.query("SELECT * FROM public.tax_invoice_lines('2025-10-01', '2026-10-01') WHERE invoice_id = $1", [line.invoice_id])).rows;
    const filled = after1.find((l) => l.sstid === '2710000000001');
    assert.deepEqual(filled.missing, []);
    assert.equal(Number(filled.vat_rate), 10);
    if (inv.customer_id) assert.ok(after1.every((l) => l.buyer_type === 1 && l.buyer_tax_id === '0012345678'));
    await expectSqlError(db, "SELECT public.set_product_tax($1, '123', NULL)", [prod.product_id], '23514');
    await expectSqlError(db, "SELECT * FROM public.tax_invoice_lines('2024-01-01', '2026-01-01')", [], '22023');
  });
});

test('a Jalali month becomes its ISO range', () => {
  assert.deepEqual(monthRange(1405, 7), { y: 1405, m: 7, from: '2026-09-23', to: '2026-10-22' });
  assert.deepEqual(monthRange(1404, 12), { y: 1404, m: 12, from: '2026-02-20', to: '2026-03-20' });
});

test('invoice header (0121): the owner sets it, every member of the store reads it, nobody else', async () => {
  await asClaims(db, ownerOf(A), async () => {
    await db.query("SELECT public.set_invoice_header('تهران، خیابان آزمون، پلاک ۱', '1234567890', '021-88001122')");
    const h = (await q1('SELECT public.invoice_header() AS h')).h;
    assert.deepEqual([h.address, h.postal_code, h.phone], ['تهران، خیابان آزمون، پلاک ۱', '1234567890', '021-88001122']);
    assert.ok(h.name);
    await expectSqlError(db, "SELECT public.set_invoice_header('x', '12', NULL)", [], '23514');
  });
  await asClaims(db, tenant(A), async () => {
    await expectSqlError(db, "SELECT public.set_invoice_header('x', NULL, NULL)", [], '42501');
    assert.ok((await q1('SELECT public.invoice_header() AS h')).h.name);
  });
  const B = seedUuid('seller:arian');
  await asClaims(db, tenant(B), async () => {
    assert.equal((await q1('SELECT public.invoice_header() AS h')).h.address ?? null, null);
  });
});
