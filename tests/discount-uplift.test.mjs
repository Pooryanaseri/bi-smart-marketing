// Migration 0016: the GR-06 discount gate uses measured uplift, not a typed one (review M-04).
// Rolled-back transactions on the dev database.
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
// accepted -> incentive_estimate; refused by GR-06 -> estimate
const est = (r) => r.incentive_estimate ?? r.estimate;
const submit = (id) => asRole(db, 'app_worker', async () =>
  (await db.query("SELECT app.submit_campaign_at($1, '2026-10-01') AS r", [id])).rows[0].r);

/** A 10% discount cross-sell that claims a +10 pp uplift (passes the gate when trusted). */
async function discountCampaign(uplift = 10) {
  const ev = (await q1("INSERT INTO public.events_calendar (title, event_date, type) VALUES ('حراج', '2026-10-15', 'promotion') RETURNING id")).id;
  return (await q1(
    `INSERT INTO public.campaigns (name, objective, audience, message, channel, control_group_pct, attribution_window_days,
       incentive_type, incentive_discount_pct, expected_uplift_pct, calendar_event_id)
     VALUES ('تخفیف آزمون', 'cross_sell', '{"segments":["Opportunity"]}', 'در حراج پاییزه خرید بعدی شما ۱۰٪ تخفیف دارد.',
       'sms', 25, 14, 'discount', 10, $1, $2) RETURNING id`, [uplift, ev])).id;
}

/** A past discount campaign of the current seller with a given measured outcome. */
async function pastDiscount(outcome, t, c) {
  const id = await discountCampaign(5);
  const seller = (await q1('SELECT seller_id FROM public.campaigns WHERE id = $1', [id])).seller_id;
  await asRole(db, 'none', () => db.query(
    `INSERT INTO public.action_outcome_logs (seller_id, action_id, action_type, outcome, evidence)
     VALUES ($1, $2, 'campaign', $3, $4)`,
    [seller, id, outcome, { treatment: { customers: t[0], converters: t[1] }, control: { customers: c[0], converters: c[1] } }]));
  return id;
}

test('without history the typed uplift is capped and flagged for the owner', async () => {
  await asClaims(db, tenant(A), async () => {
    const r = await submit(await discountCampaign(40));
    assert.equal(r.accepted, true);
    const u = r.incentive_estimate.uplift;
    assert.deepEqual([u.source, Number(u.asserted_uplift_pp), Number(u.cap_pp), Number(u.used_uplift_pp)],
      ['asserted_unproven', 40, 10, 10]);
    assert.equal(Number(r.incentive_estimate.expected_uplift_pp), 10);
    assert.ok(r.approval_triggers.includes('unproven_uplift'));
    assert.equal(r.status, 'pending_approval');
  });
});

test('the same campaign is refused once measured discounts showed no real effect', async () => {
  await asClaims(db, tenant(A), async () => {
    assert.equal((await submit(await discountCampaign(10))).accepted, true, 'passes on the typed number alone');
    await pastDiscount('not_positive', [200, 40], [200, 40]);       // treatment = control
    const r = await submit(await discountCampaign(10));
    assert.equal(r.accepted, false);
    assert.equal(r.reason, 'non_incremental_profit');
    const u = r.estimate.uplift;
    assert.deepEqual([u.source, Number(u.measured_uplift_pp), Number(u.lower95_uplift_pp), Number(u.used_uplift_pp)],
      ['measured', 0, 0, 0]);
    assert.equal(u.measured_campaigns, 1);
  });
});

test('a real measured effect is used at its lower 95% bound; the typed value can only lower it', async () => {
  await asClaims(db, tenant(A), async () => {
    await pastDiscount('positive', [200, 120], [200, 40]);
    // Δ = 0.60 − 0.20 = 0.40; SE = √(.6·.4/200 + .2·.8/200) = 0.04472; lower = 0.40 − 1.96·SE = 0.3123
    const high = est(await submit(await discountCampaign(90))).uplift;
    assert.equal(Number(high.measured_uplift_pp), 40);
    assert.equal(Number(high.lower95_uplift_pp), 31.23);
    assert.equal(Number(high.used_uplift_pp), 31.23, 'an optimistic claim cannot exceed the evidence');
    const low = est(await submit(await discountCampaign(5))).uplift;
    assert.equal(Number(low.used_uplift_pp), 5);
  });
});

test('incomplete or too-small measurements and other sellers\' history are ignored', async () => {
  await asClaims(db, tenant(A), async () => {
    await pastDiscount('pending', [200, 200], [200, 0]);
    await pastDiscount('insufficient_sample', [5, 5], [5, 0]);
    const u = (await submit(await discountCampaign(40))).incentive_estimate.uplift;
    assert.equal(u.source, 'asserted_unproven');
  });
  // B's history (inside this transaction) must not count for A
  await asClaims(db, tenant(B), async () => {
    await pastDiscount('not_positive', [200, 40], [200, 40]);
    const ev = await asRole(db, 'none', () => q1(
      "SELECT app.discount_uplift_evidence($1, gen_random_uuid(), 40, 10) AS r", [A]));
    assert.equal(ev.r.source, 'asserted_unproven');
  });
});

test('the cap is an owner setting, audited; the evidence function is not exposed', async () => {
  await asClaims(db, tenant(A), async () => {
    await db.query('UPDATE public.messaging_settings SET unproven_uplift_cap_pp = 50');
    assert.equal(Number((await q1('SELECT unproven_uplift_cap_pp AS v FROM public.messaging_settings')).v), 10, 'staff change is ignored by RLS');
  });
  await asClaims(db, ownerOf(A), async () => {
    await db.query('UPDATE public.messaging_settings SET unproven_uplift_cap_pp = 0');
    const e = await q1("SELECT before, after FROM public.audit_log WHERE entity = 'messaging_settings' ORDER BY seq DESC LIMIT 1");
    assert.deepEqual([Number(e.before.unproven_uplift_cap_pp), Number(e.after.unproven_uplift_cap_pp)], [10, 0]);
    // cap 0 = no unproven discounts at all
    const r = await submit(await discountCampaign(40));
    assert.equal(r.reason, 'non_incremental_profit');
    await expectSqlError(db, 'UPDATE public.messaging_settings SET unproven_uplift_cap_pp = 101', [], '23514');
  });
  for (const role of ['authenticated', 'anon', 'app_worker']) {
    const r = await q1("SELECT has_function_privilege($1, 'app.discount_uplift_evidence(uuid,uuid,numeric,numeric)', 'EXECUTE') AS x", [role]);
    assert.equal(r.x, false, role);
  }
});
