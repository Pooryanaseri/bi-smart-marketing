import { asLegacyMember as asClaims } from './legacy-billing.mjs';
// Migration 0180: the subscription is priced by the store's size, measured by the app (valid completed invoices of the
// last 90 days, a month = count × 30 ÷ days), never by a figure the seller types; the band is locked on the payment
// at the start of the term; the floor stays the small store's price; the success fee is off. Rolled back.
import { after, before, test } from 'node:test';
import assert from 'node:assert/strict';
import { randomUUID } from 'node:crypto';
import { SEED_ANCHOR, seedUuid } from '../scripts/seed.mjs';
import { sizeText } from '../src/lib/billing.mjs';
import { client, expectSqlError, ownerOf, tenant } from './helpers.mjs';

const A = seedUuid('seller:negarin');
let db;
before(async () => { db = client(); await db.connect(); });
after(() => db.end());
const q1 = async (sql, params) => (await db.query(sql, params)).rows[0];
const asSuper = async (fn) => { await db.query('RESET ROLE'); try { return await fn(); } finally { await db.query('SET LOCAL ROLE authenticated'); } };
// Keep the sample purchases inside their original 90-day window. Each legacy test rolls back.
const recentHistory = () => asSuper(() => db.query(`UPDATE public.invoices SET purchased_at = purchased_at +
    ((now() AT TIME ZONE 'Asia/Tehran')::date - $2::date) * interval '1 day'
  WHERE seller_id=$1 AND purchased_at < app.day_start($2::date)`, [A, SEED_ANCHOR]));
const bands = (medium, large) => asSuper(() => db.query(`UPDATE public.billing_size_bands
  SET min_monthly_invoices = CASE key WHEN 'small' THEN 0 WHEN 'medium' THEN $1::int ELSE $2::int END`, [medium, large]));
const quote = async (plan, m, code = null) => (await q1('SELECT public.billing_quote($1, $2, $3) AS q', [plan, m, code])).q;

test('the bands as seeded; the success fee off on the three tiers; their floor is the small store\'s price', async () => {
  const b = (await db.query('SELECT key, min_monthly_invoices AS m, multiplier::float8 AS x FROM public.billing_size_bands ORDER BY m')).rows;
  assert.deepEqual(b.map((r) => [r.key, r.m, r.x]), [['small', 0, 1], ['medium', 600, 1.5], ['large', 2000, 2.5]]);
  const p = (await db.query("SELECT key, floor_monthly_toman::bigint AS f, success_rate_pct FROM public.billing_plans WHERE key IN ('base', 'support', 'premium') ORDER BY key")).rows;
  assert.ok(p.every((r) => Number(r.f) === 5_000_000 && r.success_rate_pct === null));
});

test('the size is the app\'s own count of the store\'s valid invoices, and only of the claimed store', async () => {
  await asClaims(db, ownerOf(A), async () => {
    const s = (await q1('SELECT app.store_size() AS s')).s;
    const want = await asSuper(() => q1(`SELECT count(*) FILTER (WHERE purchased_at >= now() - interval '90 days')::int AS n, min(purchased_at) AS first
      FROM public.v_valid_invoices WHERE seller_id = $1 AND status = 'completed' AND purchased_at < now()`, [A]));
    assert.equal(s.invoices, want.n);
    const days = Math.min(90, Math.max(1, Math.ceil((Date.now() - new Date(want.first).getTime()) / 86_400_000)));
    assert.equal(s.days, days);
    if (s.basis !== 'new_store') assert.equal(s.monthly_invoices, Math.round(want.n * 30 / days));
    assert.match(s.rule, /90 days/);
  });
  // a store with no sales yet: the smallest band
  const B = seedUuid('seller:arian');
  await asClaims(db, ownerOf(B), async () => {
    await asSuper(() => db.query("SET LOCAL session_replication_role = 'replica'"));
    await asSuper(() => db.query("UPDATE public.invoices SET status = 'cancelled' WHERE seller_id = $1", [B]));
    const s = (await q1('SELECT app.store_size() AS s')).s;
    assert.deepEqual([s.band, s.basis, s.invoices], ['small', 'new_store', 0]);
  });
});

test('price = the tier × the size multiplier; locked on the payment with its evidence; the floor under codes', async () => {
  await asClaims(db, ownerOf(A), async () => {
    await recentHistory();
    await asSuper(() => db.query("UPDATE public.billing_plans SET active = true WHERE key IN ('base', 'support', 'premium')"));
    await bands(1_000_000, 2_000_000);                                                  // everyone small
    const small = await quote('support', 3);
    assert.deepEqual([Number(small.amount_rial), small.size.band], [300_000_000, 'small']);
    await bands(1, 2_000_000);                                                          // the sample store is medium now
    const s = (await q1('SELECT app.store_size() AS s')).s;
    assert.equal(s.band, 'medium', 'the sample store sold in the last 90 days');
    const med = await quote('support', 3);
    assert.deepEqual([Number(med.list_rial), Number(med.amount_rial), Number(med.size.multiplier)], [450_000_000, 450_000_000, 1.5]);
    assert.equal(Number((await quote('base', 12)).amount_rial), 7_500_000 * 12 * 10 * 0.9);   // ×1.5, 12 months 10% off
    await bands(1, 2);                                                                  // large: ×2.5
    assert.equal(Number((await quote('support', 6)).amount_rial), Math.round(10_000_000 * 2.5) * 6 * 10 * 0.95);
    // a code never takes it under the small store's floor
    await asSuper(() => db.query("INSERT INTO public.billing_coupons (code, percent_off) VALUES ('HALFHALF', 90)"));
    assert.equal(Number((await quote('base', 3, 'HALFHALF')).amount_rial), 150_000_000);
    // the band is locked on the payment at the start of the term
    const p = (await q1("SELECT public.billing_start('base', 3, 'sandbox', $1) AS r", [randomUUID()])).r;
    assert.equal(p.size_band, 'large');
    const row = await q1('SELECT size_band, size_multiplier::float8 AS m, size_evidence, amount_rial FROM public.billing_payments WHERE id = $1', [p.id]);
    assert.deepEqual([row.size_band, row.m, Number(row.amount_rial)], ['large', 2.5, Math.round(5_000_000 * 2.5) * 3 * 10]);
    assert.equal(row.size_evidence.invoices, s.invoices);
    // the bands changing later does not touch it
    await bands(1_000_000, 2_000_000);
    assert.equal((await q1('SELECT size_band FROM public.billing_payments WHERE id = $1', [p.id])).size_band, 'large');
    // the old plan without a floor is not priced by size
    await asSuper(() => db.query("UPDATE public.billing_plans SET monthly_toman = 500000, active = true WHERE key = 'standard'"));
    await bands(1, 2);
    const std = await quote('standard', 3);
    assert.deepEqual([Number(std.amount_rial), std.size], [15_000_000, null]);
  });
});

test('the operator sets the bands (audited); a bigger store never gets a smaller multiplier; others cannot', async () => {
  await asClaims(db, ownerOf(A), async () => {
    await expectSqlError(db, "SELECT public.operator_set_size_band('medium', 500, 1.4)", [], '42501');
    await asSuper(() => db.query('INSERT INTO public.platform_operators (user_id) VALUES ($1) ON CONFLICT DO NOTHING', [ownerOf(A).sub]));
    await db.query("SELECT public.operator_set_size_band('medium', 500, 1.4)");
    await expectSqlError(db, "SELECT public.operator_set_size_band('small', 10, 1)", [], '22023');
    await expectSqlError(db, "SELECT public.operator_set_size_band('large', 3000, 1.2)", [], '22023');
    await expectSqlError(db, "SELECT public.operator_set_size_band('medium', 500, 11)", [], '22023');
    await expectSqlError(db, "SELECT public.operator_set_plan('base', 'پایه', 4000000, true)", [], '22023');   // the floor
    const st = (await q1('SELECT public.operator_billing_state() AS s')).s;
    assert.deepEqual(st.size_bands.map((b) => [b.key, b.min_monthly_invoices, Number(b.multiplier)]), [['small', 0, 1], ['medium', 500, 1.4], ['large', 2000, 2.5]]);
    assert.equal(Number((await asSuper(() => q1("SELECT count(*) AS n FROM public.operator_audit WHERE action = 'size_band.set' AND user_id = $1", [ownerOf(A).sub]))).n), 1);
  });
  await asClaims(db, tenant(A), async () => {
    assert.equal((await db.query('SELECT * FROM public.billing_size_bands')).rows.length, 3);   // a price list: everyone reads it
    await expectSqlError(db, "UPDATE public.billing_size_bands SET multiplier = 1", [], '42501');
  });
});

test('the size line says why, from the count (GR-09)', () => {
  assert.equal(sizeText(null), null);
  assert.match(sizeText({ band: 'medium', name_fa: 'متوسط', multiplier: 1.5, invoices: 2400, days: 90, monthly_invoices: 800, basis: 'last_90_days' }),
    /متوسط \(ضریب ۱٫۵\).*۲٬۴۰۰ فاکتور معتبر در ۹۰ روز گذشته.*۸۰۰/);
  assert.match(sizeText({ band: 'small', name_fa: 'کوچک', multiplier: 1, invoices: 12, days: 9, monthly_invoices: null, basis: 'new_store' }), /هنوز سابقه فروش کافی/);
  assert.match(sizeText({ band: 'small', name_fa: 'کوچک', multiplier: 1, invoices: 80, days: 20, monthly_invoices: 120, basis: 'short_history' }), /۲۰ روز گذشته/);
});

test('0181: several purchases in one invoice do not shrink the store — item lines ÷ lines per invoice count when larger', async () => {
  await asClaims(db, ownerOf(A), async () => {
    await recentHistory();
    const s = (await q1('SELECT app.store_size() AS s')).s;
    const lines = Number((await asSuper(() => q1(`SELECT count(*) AS n FROM public.invoice_items it JOIN public.v_valid_invoices i ON i.id = it.invoice_id
      WHERE it.seller_id = $1 AND i.status = 'completed' AND i.purchased_at >= now() - interval '90 days' AND i.purchased_at < now()`, [A]))).n);
    assert.deepEqual([s.lines, Number(s.lines_per_invoice), s.equivalent_invoices, s.measured_by], [lines, 4, Math.floor(lines / 4), 'invoices']);
    // the operator sets 1 line an invoice: the lines count now (the sample store has more lines than invoices)
    await asSuper(() => db.query('INSERT INTO public.platform_operators (user_id) VALUES ($1) ON CONFLICT DO NOTHING', [ownerOf(A).sub]));
    await expectSqlError(db, 'SELECT public.operator_set_lines_per_invoice(0.5)', [], '22023');
    await db.query('SELECT public.operator_set_lines_per_invoice(1)');
    const t = (await q1('SELECT app.store_size() AS s')).s;
    assert.ok(lines > s.invoices, 'the sample store has invoices with several lines');
    assert.deepEqual([t.measured_by, t.equivalent_invoices], ['lines', lines]);
    if (t.basis !== 'new_store') assert.equal(t.monthly_invoices, Math.round(lines * 30 / t.days));
    assert.match(sizeText(t), /ردیف کالا/);
    assert.equal(Number((await q1('SELECT public.operator_billing_state() AS s')).s.lines_per_invoice), 1);
  });
  await asClaims(db, tenant(A), async () => {
    await expectSqlError(db, 'SELECT public.operator_set_lines_per_invoice(3)', [], '42501');
  });
});

test('0182: lines per invoice by the store\'s trade (its business profile), else the general figure', async () => {
  const seeded = Object.fromEntries((await db.query('SELECT industry_key, lines_per_invoice::float8 AS n FROM public.billing_industry_lines')).rows.map((r) => [r.industry_key, r.n]));
  const { INDUSTRIES } = await import('../src/lib/business-profile.mjs');
  assert.deepEqual(Object.keys(seeded).sort(), Object.keys(INDUSTRIES).sort(), 'every trade has a figure');
  assert.deepEqual([seeded.grocery, seeded.wholesale, seeded.jewelry, seeded.fashion], [8, 10, 2, 3]);
  await asClaims(db, ownerOf(A), async () => {
    await recentHistory();
    await asSuper(() => db.query('DELETE FROM public.business_profiles WHERE seller_id = $1', [A]));
    let s = (await q1('SELECT app.store_size() AS s')).s;
    assert.deepEqual([s.industry, Number(s.lines_per_invoice)], [null, 4]);              // no trade chosen: the general figure
    await asSuper(() => db.query(`INSERT INTO public.business_profiles (seller_id, industry_key, sales_channels, purchase_cycle, has_inventory, customer_type, seasonal)
      VALUES ($1, 'grocery', '{in_store}', 'weekly', true, 'consumer', false)`, [A]));
    s = (await q1('SELECT app.store_size() AS s')).s;
    assert.deepEqual([s.industry, Number(s.lines_per_invoice), s.equivalent_invoices], ['grocery', 8, Math.floor(s.lines / 8)]);
    await asSuper(() => db.query('INSERT INTO public.platform_operators (user_id) VALUES ($1) ON CONFLICT DO NOTHING', [ownerOf(A).sub]));
    await db.query("SELECT public.operator_set_industry_lines('grocery', 1)");
    await expectSqlError(db, "SELECT public.operator_set_industry_lines('nope', 3)", [], '22023');
    s = (await q1('SELECT app.store_size() AS s')).s;
    assert.deepEqual([Number(s.lines_per_invoice), s.measured_by], [1, 'lines']);
    assert.match(sizeText(s), /در صنف سوپرمارکت/);
    assert.equal(Number((await q1('SELECT public.operator_billing_state() AS s')).s.industry_lines.grocery), 1);
  });
  await asClaims(db, tenant(A), async () => {
    await expectSqlError(db, "SELECT public.operator_set_industry_lines('grocery', 3)", [], '42501');
  });
});
