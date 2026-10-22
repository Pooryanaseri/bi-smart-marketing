// Migration 0088: the owner's discount offer to people who asked and did not buy (GR-06 decides, GR-07 approves),
// and prospects (no purchase yet) are now assigned to the campaigns named for them. Rolled-back transactions.
import { after, before, test } from 'node:test';
import assert from 'node:assert/strict';
import { SEED_ANCHOR, seedUuid } from '../scripts/seed.mjs';
import { asClaims, asRole, clearSuggestions, client, expectSqlError, ownerOf, tenant } from './helpers.mjs';

const A = seedUuid('seller:negarin');
const JOB = (seller) => ({ sub: '00000000-0000-0000-0000-00000000a0b3', role: 'authenticated', seller_id: seller });
const DISPATCH_AT = `${SEED_ANCHOR}T07:00:00Z`;
const PRODUCT = seedUuid('test:inquiry-offer:product');
let db;

before(async () => { db = client(); await db.connect(); });
after(() => db.end());

const q1 = async (sql, params) => (await db.query(sql, params)).rows[0];
const admin = (fn) => asRole(db, 'none', fn);
const claims = (c) => db.query("SELECT set_config('request.jwt.claims', $1, true)", [JSON.stringify(c)]);
const rec = async (p) => (await q1('SELECT public.record_inquiry($1::jsonb) AS r', [JSON.stringify(p)])).r;
const backdate = (id, days) => admin(() => db.query(
  "UPDATE public.inquiries SET created_at = app.day_start($2::date) - make_interval(days => $3) + interval '12 hours' WHERE id = $1", [id, SEED_ANCHOR, days]));
async function asJob(fn) {
  await claims(JOB(A));
  try { return await asRole(db, 'app_worker', fn); } finally { await claims(ownerOf(A)); }
}
const nightly = (asOf = SEED_ANCHOR) => asJob(async () => (await q1('SELECT public.generate_suggestions($1::date) AS r', [asOf])).r);
const execute = () => asJob(async () => (await q1('SELECT public.execute_suggestions($1::date, $2::timestamptz) AS r', [SEED_ANCHOR, DISPATCH_AT])).r);
const byKey = (key) => admin(() => q1('SELECT * FROM public.smart_suggestions WHERE seller_id = $1 AND idempotency_key = $2', [A, key]));
const offerSettings = (enabled, pct, days = 7) => db.query(
  'UPDATE public.messaging_settings SET inquiry_offer_enabled = $1, inquiry_offer_discount_pct = $2, inquiry_offer_after_days = $3', [enabled, pct, days]);

/** a product worth 900,000 that costs 400,000, in stock; and a prospect (no purchase) who asked about it, with consent */
async function prospect(daysAgo, phone = '09127001122', outcome = 'thinking') {
  await admin(async () => {
    await clearSuggestions(db);
    await db.query(`INSERT INTO public.products (id, seller_id, sku, name, cost_price, sale_price, is_active)
      VALUES ($1, $2, 'OFFER-1', 'کت مخمل', 400000, 900000, true) ON CONFLICT (id) DO NOTHING`, [PRODUCT, A]);
    await db.query(`INSERT INTO public.inventory_events (seller_id, product_id, event_type, quantity, occurred_at, source)
      VALUES ($1, $2, 'receipt', 10, app.day_start($3::date) - interval '60 days', 'manual')`, [A, PRODUCT, SEED_ANCHOR]);
  });
  const r = await rec({ channel: 'in_store', product_id: PRODUCT, outcome, phone, sms_permission: true });
  await backdate(r.inquiry_id, daysAgo);
  return r;
}

test('the owner sets the offer (audited); staff cannot; off by default -> nothing', async () => {
  await asClaims(db, tenant(A), async () => {
    const r = await db.query('UPDATE public.messaging_settings SET inquiry_offer_enabled = true');
    assert.equal(r.rowCount, 0, 'staff change no messaging setting (RLS)');
  });
  await asClaims(db, ownerOf(A), async () => {
    const r = await prospect(8);
    await nightly();
    assert.equal(await byKey(`inquiry_offer:${r.inquiry_id}`), undefined, 'off by default');
    await offerSettings(true, 10);
    const a = await admin(() => q1("SELECT after FROM public.audit_log WHERE seller_id = $1 AND entity = 'messaging_settings' ORDER BY seq DESC LIMIT 1", [A]));
    assert.deepEqual([a.after.inquiry_offer_enabled, Number(a.after.inquiry_offer_discount_pct), a.after.inquiry_offer_after_days], [true, 10, 7]);
    await expectSqlError(db, 'UPDATE public.messaging_settings SET inquiry_offer_discount_pct = 80', [], '23514');
  });
});

test('N days after asking: a profitable offer waits for the owner; a deep one that loses money is an explicit no action', async () => {
  await asClaims(db, ownerOf(A), async () => {
    const r = await prospect(8);
    const early = await rec({ channel: 'in_store', product_id: PRODUCT, outcome: 'thinking', phone: '09127003344', sms_permission: true });
    await backdate(early.inquiry_id, 5);                           // not yet N days
    await offerSettings(true, 10);
    await nightly();
    const s = await byKey(`inquiry_offer:${r.inquiry_id}`);
    assert.deepEqual([s.suggestion_type, s.status, s.recommended_incentive, s.risk_level, s.reason_code],
      ['inquiry_offer', 'pending_approval', 'discount', 'high', 'inquiry_offer'], 'GR-07: waits for the owner');
    const d = s.reason_metadata_json.discount;
    assert.deepEqual([Number(d.discount_pct), d.set_by, d.organic_probability_source.source], [10, 'owner', 'default']);
    const p0 = Number(d.organic_purchase_probability), p1 = Number(d.purchase_probability_with_discount);
    assert.equal(p0, 0.1);
    const want = Math.round(p1 * (900000 * 0.9 - 400000) - p0 * (900000 - 400000)) - Number(s.reason_metadata_json.message_cost);
    assert.equal(Number(s.expected_net_profit), want);
    assert.ok(want > 0);
    assert.equal(await byKey(`inquiry_offer:${early.inquiry_id}`), undefined, 'before N days nothing');
    // once per inquiry
    await nightly('2026-10-02');
    assert.equal((await admin(() => q1("SELECT count(*)::int AS n FROM public.smart_suggestions WHERE idempotency_key = $1", [`inquiry_offer:${r.inquiry_id}`]))).n, 1);
  });
  await asClaims(db, ownerOf(A), async () => {
    const r = await prospect(8);
    await offerSettings(true, 45);                                  // capped at max_discount_pct (30) and still a loss
    await nightly();
    const s = await byKey(`inquiry_offer:${r.inquiry_id}`);
    assert.deepEqual([s.suggestion_type, s.status, s.reason_code], ['no_action', 'cancelled', 'discount_not_profitable']);
    assert.equal(Number(s.reason_metadata_json.discount.discount_pct), 30);
    assert.ok(Number(s.expected_net_profit) <= 0);
    assert.match(s.description, /سود خالص افزایشی ندارد/);
  });
});

test('organic probability: measured from earlier inquiries that bought anyway after N days (upper 95%), else 10%', async () => {
  await asClaims(db, ownerOf(A), async () => {
    await prospect(8);
    // 25 earlier inquiries, 40 days old, not bought after 7 days; 5 bought on day 9 without an offer
    const custs = (await admin(() => db.query('SELECT id FROM public.customers WHERE seller_id = $1 AND erased_at IS NULL ORDER BY id LIMIT 25', [A]))).rows;
    for (const [k, c] of custs.entries()) {
      const id = (await admin(() => q1(`INSERT INTO public.inquiries (seller_id, customer_id, channel, product_id, outcome, created_at)
        VALUES ($1, $2, 'in_store', $3, 'thinking', app.day_start($4::date) - interval '40 days') RETURNING id`, [A, c.id, PRODUCT, SEED_ANCHOR]))).id;
      if (k < 5) {
        const inv = (await admin(() => q1(`INSERT INTO public.invoices (seller_id, customer_id, order_number, status, subtotal, total_amount, net_profit, purchased_at)
          VALUES ($1, $2, $3, 'completed', 1, 1, 0, app.day_start($4::date) - interval '31 days') RETURNING id`, [A, c.id, `OFF-${k}`, SEED_ANCHOR]))).id;
        await admin(() => db.query("UPDATE public.inquiries SET status = 'converted', converted_invoice_id = $2 WHERE id = $1", [id, inv]));
      }
    }
    const p = (await admin(() => q1('SELECT app.inquiry_organic_p0($1, $2::date, 7) AS p', [A, SEED_ANCHOR]))).p;
    const hi = (await q1('SELECT round(app.wilson_hi(5, 25), 4)::float8 AS h')).h;
    assert.deepEqual([p.inquiries, p.bought_anyway, p.source, Number(p.p0)], [25, 5, 'measured_upper95', hi]);
  });
});

test('approved: a discount campaign that reaches the prospect, priced from the inquiry by the gate, approved by the owner again', async () => {
  await asClaims(db, ownerOf(A), async () => {
    const r = await prospect(8);
    await offerSettings(true, 10);
    await nightly();
    const s = await byKey(`inquiry_offer:${r.inquiry_id}`);
    await db.query("SELECT public.decide_suggestion($1, true, 'تخفیف ده درصد برای استعلام')", [s.id]);
    const ex = await execute();
    assert.equal(ex.campaigns_rejected, 0, JSON.stringify(ex));
    const c = await admin(() => q1(`SELECT c.id, c.objective, c.incentive_type, c.incentive_discount_pct::float8 AS d, c.status, c.risk
      FROM public.campaigns c JOIN public.smart_suggestions sg ON sg.campaign_id = c.id WHERE sg.id = $1`, [s.id]));
    assert.deepEqual([c.objective, c.incentive_type, c.d, c.status], ['inquiry_conversion', 'discount', 10, 'pending_approval'], 'GR-07');
    // the prospect (no purchase) is in the campaign: the 0087 gap
    const a = await admin(() => q1('SELECT group_name, segment FROM public.campaign_assignments WHERE campaign_id = $1 AND customer_id = $2', [c.id, r.customer_id]));
    assert.equal(a.segment, 'Prospect');
    assert.ok(['treatment', 'control'].includes(a.group_name));
  });
});

test('0087 gap: a free follow-up to a prospect is assigned and queued, not dropped', async () => {
  await asClaims(db, ownerOf(A), async () => {
    const r = await prospect(3, '09127005566');
    await nightly();
    const s = await byKey(`inquiry_followup:${r.inquiry_id}`);
    assert.equal(s.status, 'approved');
    await admin(() => db.query('UPDATE public.messaging_settings SET messaging_enabled = true WHERE seller_id = $1', [A]));
    await execute();
    const a = await admin(() => q1(`SELECT a.group_name, a.segment, (SELECT count(*)::int FROM public.campaign_logs l WHERE l.campaign_id = a.campaign_id AND l.customer_id = a.customer_id) AS logs
      FROM public.campaign_assignments a JOIN public.smart_suggestions sg ON sg.campaign_id = a.campaign_id AND sg.customer_id = a.customer_id WHERE sg.id = $1`, [s.id]));
    assert.equal(a.segment, 'Prospect');
    assert.equal(a.logs, a.group_name === 'treatment' ? 1 : 0, 'treated: queued; control: held out');
  });
});
