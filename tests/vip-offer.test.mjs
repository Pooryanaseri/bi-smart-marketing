// Migration 0125: a discount for every VIP customer, its size set and approved by the owner. Those without SMS consent
// get it at the till too; the whole offer must still have positive expected incremental net profit (GR-06), and the
// control group never gets it. Rolled back on the dev database.
import { after, before, test } from 'node:test';
import assert from 'node:assert/strict';
import { randomUUID } from 'node:crypto';
import { SEED_ANCHOR, seedUuid } from '../scripts/seed.mjs';
import { asClaims, client, expectSqlError, ownerOf, tenant } from './helpers.mjs';

const A = seedUuid('seller:negarin');
let db;
before(async () => { db = client(); await db.connect(); });
after(() => db.end());
const q1 = async (sql, params) => (await db.query(sql, params)).rows[0];
const MSG = 'مشتری ویژه گرامی، برای شما تخفیف ویژه‌ای در پوشاک نگارین در نظر گرفته‌ایم.';
// a measured-looking uplift so the offer can pass the gate on the small dev data (inside the rolled-back transaction)
const phoneFor = async (id, phone) => {
  await db.query('RESET ROLE');
  await db.query('UPDATE public.customers SET phone = $2 WHERE id = $1', [id, phone]);
  await db.query('SET LOCAL ROLE authenticated');
  return phone;
};
const generousUplift = async () => {
  await db.query('RESET ROLE');
  await db.query('UPDATE public.messaging_settings SET unproven_discount_uplift_pp = 10, unproven_uplift_cap_pp = 10 WHERE seller_id = $1', [A]);
  await db.query('SET LOCAL ROLE authenticated');
};
// The offer computes RFM for today in Tehran. Keep the synthetic purchase history
// at its seeded age, inside the rolled-back test, even months after the seed date.
const consentAllButOneVip = async () => {
  await db.query('RESET ROLE');
  await db.query(`UPDATE public.invoices SET purchased_at = purchased_at +
      ((now() AT TIME ZONE 'Asia/Tehran')::date - $2::date) * interval '1 day'
    WHERE seller_id=$1 AND purchased_at < app.day_start($2::date)`, [A, SEED_ANCHOR]);
  await db.query('SET LOCAL ROLE authenticated');
  const { rows } = await db.query(`SELECT cu.id, cu.consent_sms
    FROM public.customer_rfm_fast((now() AT TIME ZONE 'Asia/Tehran')::date) m
    JOIN public.customers cu ON cu.id=m.customer_id AND cu.seller_id=m.seller_id
    WHERE m.segment='VIP' AND cu.phone IS NOT NULL AND cu.erased_at IS NULL
      AND NOT cu.archived_for_marketing AND NOT app.in_global_holdout(cu.seller_id,cu.id)
    ORDER BY cu.consent_sms, cu.code`);
  assert.ok(rows.length >= 2, 'need two eligible VIPs in the test store');
  for (const [i, cu] of rows.entries()) {
    if (cu.consent_sms !== (i > 0)) await db.query(
      "SELECT public.set_channel_consent($1,'sms',$2,'فرم رضایت آزمایشی فروشگاه')", [cu.id,i > 0]);
  }
};

test('only the owner sets it; the amount is checked', async () => {
  await asClaims(db, tenant(A), () => expectSqlError(db, 'SELECT public.vip_offer_create(5, NULL, 7, $1)', [MSG], '42501'));
  await asClaims(db, ownerOf(A), async () => {
    await expectSqlError(db, 'SELECT public.vip_offer_create(0, NULL, 7, $1)', [MSG], '22023');
    await expectSqlError(db, 'SELECT public.vip_offer_create(95, NULL, 7, $1)', [MSG], '22023');
    await expectSqlError(db, 'SELECT public.vip_offer_create(5, NULL, 90, $1)', [MSG], '22023');
    await expectSqlError(db, 'SELECT public.vip_offer_create(5, $1, 7, $2)', [['00000000-0000-0000-0000-000000000000'], MSG], 'P0002');
  });
});

test('a discount that does not pay for itself is not offered, with the break-even shown', async () => {
  await asClaims(db, ownerOf(A), async () => {
    const r = (await q1('SELECT public.vip_offer_create(25, NULL, 7, $1) AS r', [MSG])).r;
    assert.equal(r.accepted, false);
    assert.ok(Number(r.quote.expected_delta_net_profit) <= 0);
    assert.equal((await q1('SELECT status FROM public.campaigns WHERE id = $1', [r.campaign_id])).status, 'cancelled');
    assert.equal((await q1('SELECT count(*)::int AS n FROM public.customer_vip_offers($1)', [seedUuid('customer:negarin:1')])).n, 0);
  });
});

test('approved by the owner: every eligible VIP gets it at the till, consent or not; the control group does not', async () => {
  await asClaims(db, ownerOf(A), async () => {
    await generousUplift();
    await consentAllButOneVip();
    // the control group is a random draw per campaign: on a small store every VIP of one kind can land in it, so
    // draw again (a new campaign, the earlier one undone) until both a messaged VIP and an unmessaged one are outside it
    let r, ready = false;
    for (let i = 0; i < 25; i += 1) {
      await db.query('SAVEPOINT vip_draw');
      r = (await q1('SELECT public.vip_offer_create(1, NULL, 7, $1) AS r', [MSG])).r;
      const both = r.accepted !== false && (await q1(`SELECT bool_or(a.group_name = 'treatment') AND bool_or(a.group_name = 'excluded'
          AND a.exclusion_reason IN ('no_consent', 'no_phone') AND a.bucket >= c.control_group_pct) AS ok
        FROM public.campaign_assignments a JOIN public.campaigns c ON c.id = a.campaign_id WHERE a.campaign_id = $1`, [r.campaign_id])).ok;
      if (both) { ready = true; break; }
      await db.query('ROLLBACK TO SAVEPOINT vip_draw');
    }
    assert.ok(ready, 'no valid draw with both messaged and unmessaged VIPs: ' + JSON.stringify(r));
    assert.notEqual(r.accepted, false, JSON.stringify(r));
    assert.equal(r.status, 'pending_approval');
    assert.ok(Number(r.quote.expected_delta_net_profit) > 0);
    // the parts are rounded on their own: they add up to the total within one toman
    assert.ok(Math.abs(Number(r.quote.expected_delta_net_profit) - Number(r.quote.delta_messaged) - Number(r.quote.delta_unmessaged)) <= 1);
    // prepared again (a double tap): the same card, not a second one (0128)
    const again = (await q1('SELECT public.vip_offer_create(1, NULL, 7, $1) AS r', [MSG])).r;
    assert.deepEqual([again.campaign_id, again.duplicate], [r.campaign_id, true]);
    // nobody gets it before the owner approves
    const anyone = (await q1("SELECT customer_id FROM public.campaign_assignments WHERE campaign_id = $1 AND group_name = 'treatment' LIMIT 1", [r.campaign_id])).customer_id;
    assert.equal((await q1('SELECT count(*)::int AS n FROM public.customer_vip_offers($1)', [anyone])).n, 0);
    await db.query('SELECT public.decide_campaign($1, true, $2)', [r.campaign_id, 'تأیید آزمون']);

    const groups = (await db.query(`SELECT a.customer_id, a.group_name, a.exclusion_reason, a.bucket < c.control_group_pct AS control,
        (SELECT count(*) FROM public.customer_vip_offers(a.customer_id))::int AS offers, (cu.erased_at IS NOT NULL OR cu.archived_for_marketing) AS gone
      FROM public.campaign_assignments a JOIN public.campaigns c ON c.id = a.campaign_id JOIN public.customers cu ON cu.id = a.customer_id WHERE a.campaign_id = $1`, [r.campaign_id])).rows;
    for (const g of groups) {
      const eligible = !g.control && !g.gone && (g.group_name === 'treatment' || ['no_consent', 'no_phone', 'no_email', 'message_fatigue', 'recently_messaged', 'sms_undeliverable'].includes(g.exclusion_reason));
      assert.equal(g.offers, eligible ? 1 : 0, JSON.stringify(g));
    }
    assert.ok(groups.some((g) => g.offers && g.group_name === 'excluded'), 'a VIP without the message still gets it');

    // at the till: applied by itself, recorded once
    const who = groups.find((g) => g.offers && g.group_name === 'excluded');
    const phone = await phoneFor(who.customer_id, '09129990071');
    const pr = await q1('SELECT id, sale_price::numeric AS price FROM public.products WHERE is_active AND sale_price >= 1000 ORDER BY sku LIMIT 1');
    {
      const key = randomUUID();
      const s = (await q1('SELECT public.quick_sale($1) AS r', [JSON.stringify({ idempotency_key: key, phone, pay: 'cash', items: [{ product_id: pr.id, quantity: 2 }] })])).r;
      const disc = Math.round(2 * Number(pr.price) * 0.01);
      assert.equal(Number(s.vip_discount), disc);
      assert.equal(Number(s.total), 2 * Number(pr.price) - disc);
      await q1('SELECT public.quick_sale($1) AS r', [JSON.stringify({ idempotency_key: key, phone, pay: 'cash', items: [{ product_id: pr.id, quantity: 2 }] })]);
      const red = await q1('SELECT count(*)::int AS n, sum(discount_amount)::numeric AS d FROM public.vip_offer_redemptions WHERE campaign_id = $1', [r.campaign_id]);
      assert.deepEqual([red.n, Number(red.d)], [1, disc]);
    }
    const ctl = groups.find((g) => g.control && !g.gone);
    if (ctl) {
      const phone2 = await phoneFor(ctl.customer_id, '09129990072');
      {
        const s2 = (await q1('SELECT public.quick_sale($1) AS r', [JSON.stringify({ idempotency_key: randomUUID(), phone: phone2, pay: 'cash', items: [{ product_id: pr.id, quantity: 1 }] })])).r;
        assert.ok(!Number(s2.vip_discount));
      }
    }
    const res = (await db.query('SELECT * FROM public.vip_offer_results() WHERE campaign_id = $1', [r.campaign_id])).rows[0];
    assert.ok(res.offered > 0);
    assert.equal(res.pct, '1.00');
  });
});
