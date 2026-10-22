// Migration 0079: where customers come from, what winning them costs (CAC), what they are worth. Rolled-back transactions.
import { after, before, test } from 'node:test';
import assert from 'node:assert/strict';
import { randomUUID } from 'node:crypto';
import { seedUuid } from '../scripts/seed.mjs';
import { asClaims, asRole, client, expectSqlError, ownerOf, tenant } from './helpers.mjs';
import { mapWooOrder } from '../scripts/lib/shop-mapping.mjs';
import { csvToImportRows } from '../src/modules/ingestion/csv.mjs';

const A = seedUuid('seller:negarin');
const B = seedUuid('seller:arian');
const AS_OF = '2026-10-01';
let db;
before(async () => { db = client(); await db.connect(); });
after(() => db.end());
const q1 = async (sql, params) => (await db.query(sql, params)).rows[0];
const imp = async (rows) => (await q1("SELECT public.import_batch('customers', $1, $2::jsonb) AS r", [`acq-${randomUUID()}`, JSON.stringify(rows)])).r;

test('channel from a name (key or Persian) or utm source / medium; WooCommerce attribution and CSV columns reach the import row', async () => {
  const ch = async (c, s, m) => (await q1('SELECT app.acquisition_channel_of($1, $2, $3) AS c', [c, s, m])).c;
  assert.equal(await ch('اینستاگرام', null, null), 'instagram');
  assert.equal(await ch(null, 'google', 'cpc'), 'paid_search');
  assert.equal(await ch(null, 'google.com', 'organic'), 'organic_search');
  assert.equal(await ch(null, 'digikala.com', 'referral'), 'marketplace');
  assert.equal(await ch(null, null, 'typein'), 'direct');
  assert.equal(await ch(null, null, 'admin'), 'offline');
  assert.equal(await ch('رادیو', null, null), 'other');
  assert.equal(await ch(null, null, null), null);
  const woo = mapWooOrder({ id: 1, number: 1, status: 'completed', customer_id: 9, billing: { phone: '09120000000' }, line_items: [], total: '1',
    meta_data: [{ key: '_wc_order_attribution_source_type', value: 'utm' }, { key: '_wc_order_attribution_utm_source', value: 'instagram' },
      { key: '_wc_order_attribution_utm_campaign', value: 'mehr-1405' }] });
  assert.deepEqual([woo.customer.acquisition_source, woo.customer.acquisition_medium, woo.customer.acquisition_campaign], ['instagram', 'utm', 'mehr-1405']);
  const csv = csvToImportRows('customers', 'کد,نام,کانال جذب,utm_campaign\nC-9,مینا,اینستاگرام,پاییز\n');
  assert.deepEqual(csv.rows[0], { code: 'C-9', first_name: 'مینا', acquisition_channel: 'اینستاگرام', acquisition_campaign: 'پاییز' });
});

test('import: the first touch is kept; an unknown channel name is "other" with a warning', async () => {
  await asClaims(db, ownerOf(A), async () => {
    const code = `ACQ-${randomUUID().slice(0, 6).toUpperCase()}`;
    await imp([{ code, first_name: 'آزمون', acquisition_channel: 'اینستاگرام', acquisition_campaign: 'پاییز' }]);
    const get = () => q1('SELECT acquisition_channel AS c, acquisition_source AS s, acquisition_campaign AS k FROM public.customers WHERE code = $1', [code]);
    assert.deepEqual(await get(), { c: 'instagram', s: null, k: 'پاییز' });
    await imp([{ code, acquisition_source: 'google', acquisition_medium: 'cpc', acquisition_campaign: 'زمستان' }]);
    assert.deepEqual(await get(), { c: 'instagram', s: null, k: 'پاییز' }, 'a later import never overwrites the first touch');
    const code2 = `ACQ-${randomUUID().slice(0, 6).toUpperCase()}`;
    const r = await imp([{ code: code2, acquisition_channel: 'رادیو' }]);
    assert.equal((await q1('SELECT acquisition_channel AS c FROM public.customers WHERE code = $1', [code2])).c, 'other');
    assert.deepEqual((await db.query('SELECT code FROM public.import_errors WHERE batch_id = $1', [r.batch_id])).rows.map((x) => x.code), ['unknown_acquisition_channel']);
    // an existing customer without a channel gets one from a later import
    const code3 = `ACQ-${randomUUID().slice(0, 6).toUpperCase()}`;
    await imp([{ code: code3 }]);
    await imp([{ code: code3, acquisition_source: 'instagram', acquisition_medium: 'utm' }]);
    assert.deepEqual(await q1('SELECT acquisition_channel AS c, acquisition_source AS s FROM public.customers WHERE code = $1', [code3]), { c: 'instagram', s: 'instagram' });
  });
});

test('report: CAC from prorated spend and referral rewards; CLV, LTV/CAC and payback of the new customers; KPI CAC agrees', async () => {
  await asClaims(db, ownerOf(A), async () => {
    // four new customers of the last 90 days from Instagram; spend: a month fully inside the window + one half inside
    const news = (await db.query(`SELECT customer_id AS id, clv, (evidence #>> '{values,cost_to_serve,contribution}')::numeric AS contrib
      FROM public.customer_rfm($1) WHERE first_purchase_at >= app.day_start($1::date - 90) ORDER BY customer_code LIMIT 4`, [AS_OF])).rows;
    assert.equal(news.length, 4, 'the seed has new customers in the window');
    await db.query("UPDATE public.customers SET acquisition_channel = 'instagram' WHERE id = ANY ($1)", [news.map((n) => n.id)]);
    await db.query("INSERT INTO public.acquisition_spend (channel, period_start, period_end, amount) VALUES ('instagram', '2026-08-23', '2026-09-22', 3100000)");
    // 2026-06-22..2026-07-21 (30 days): the window starts 2026-07-03, so 19 of 30 days count
    await db.query("INSERT INTO public.acquisition_spend (channel, period_start, period_end, amount) VALUES ('instagram', '2026-06-22', '2026-07-21', 3000000)");
    const r = await q1("SELECT * FROM public.acquisition_report($1, 90) WHERE channel = 'instagram'", [AS_OF]);
    const spend = 3100000 + Math.round(3000000 * 19 / 30);
    assert.equal(r.new_customers, 4);
    assert.equal(Number(r.spend_entered), spend);
    assert.equal(Number(r.cac), Math.round(spend / 4));
    const clv = Math.round(news.reduce((a, n) => a + Number(n.clv), 0) / 4);
    const contrib = Math.round(news.reduce((a, n) => a + Number(n.contrib), 0) / 4);
    assert.equal(Number(r.avg_clv), clv);
    assert.equal(Number(r.ltv_cac).toFixed(2), (clv / (spend / 4)).toFixed(2));
    assert.equal(Number(r.payback).toFixed(2), (contrib / (spend / 4)).toFixed(2));
    // referral rewards of referrals registered in the window are the referral channel's cost
    const ref = await q1(`SELECT coalesce(sum(reward_for_referee), 0) + coalesce(sum(reward_for_referrer) FILTER (WHERE status = 'rewarded'), 0) AS s
      FROM public.referral_logs WHERE status <> 'rejected' AND created_at >= app.day_start($1::date - 90) AND created_at < app.day_start($1::date)`, [AS_OF]);
    const rr = await q1("SELECT coalesce(sum(referral_rewards), 0) AS s FROM public.acquisition_report($1, 90)", [AS_OF]);
    assert.equal(Number(rr.s), Math.round(Number(ref.s)));
    // the KPI uses the same numbers for the whole store
    const tot = await q1('SELECT sum(spend) AS spend, sum(new_customers) AS n FROM public.acquisition_report($1, 90)', [AS_OF]);
    const kpi = (await q1('SELECT public.kpi_summary($1, 90) AS k', [AS_OF])).k;
    const cac = Object.values(kpi).find((g) => g && typeof g === 'object' && 'cac' in g).cac;
    assert.equal(cac.available, true);
    assert.equal(Number(cac.value), Math.round(Number(tot.spend) / Number(tot.n)));
  });
});

test('spend: the owner enters it, staff and other stores only read their own; every change is audited, the 0078 costs too', async () => {
  await asClaims(db, tenant(A), () => expectSqlError(db,
    "INSERT INTO public.acquisition_spend (channel, period_start, period_end, amount) VALUES ('telegram', '2026-09-23', '2026-10-22', 1)", [], '42501'));
  await asClaims(db, ownerOf(A), async () => {
    await expectSqlError(db, "INSERT INTO public.acquisition_spend (channel, period_start, period_end, amount) VALUES ('tv', '2026-09-23', '2026-10-22', 1)", [], '23514');
    await expectSqlError(db, "INSERT INTO public.acquisition_spend (channel, period_start, period_end, amount) VALUES ('telegram', '2026-01-01', '2026-03-01', 1)", [], '23514');
    await db.query("INSERT INTO public.acquisition_spend (channel, period_start, period_end, amount) VALUES ('telegram', '2026-09-23', '2026-10-22', 500000)");
    const audit = await q1("SELECT action FROM public.audit_log WHERE entity = 'acquisition_spend' ORDER BY seq DESC LIMIT 1");
    assert.equal(audit.action, 'acquisition_spend.created');
    await db.query('INSERT INTO public.analytics_settings (return_cost_per_order) VALUES (50000) ON CONFLICT (seller_id) DO UPDATE SET return_cost_per_order = 50000');
    const a2 = await q1("SELECT after FROM public.audit_log WHERE entity = 'analytics_settings' ORDER BY seq DESC LIMIT 1");
    assert.equal(Number(a2.after.return_cost_per_order), 50000);
  });
  await asClaims(db, ownerOf(B), async () => {
    assert.equal(Number((await q1('SELECT count(*) AS n FROM public.acquisition_spend')).n), 0, 'another store sees none of it');
  });
});
