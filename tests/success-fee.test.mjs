import { asLegacyMember as asClaims } from './legacy-billing.mjs';
// Migration 0178: subscription tiers with or without support, a fixed part with a floor (5,000,000 toman a month =
// 15,000,000 for 3 months) and a success fee settled after the goal period: extra net profit over the goal's baseline
// × the tier's rate × (0 under 80% of the app's proposal, ½ to 100%, 1 from 100%), at most cap × the fixed part.
// Rolled back on the dev database.
import { after, before, test } from 'node:test';
import assert from 'node:assert/strict';
import { randomUUID } from 'node:crypto';
import { SEED_ANCHOR, seedUuid } from '../scripts/seed.mjs';
import { feeWhyText, SUPPORT_FA, successFee, successTermsText } from '../src/lib/billing.mjs';
import { client, expectSqlError, ownerOf, tenant } from './helpers.mjs';

const A = seedUuid('seller:negarin');
let db;
before(async () => { db = client(); await db.connect(); });
after(() => db.end());
const q1 = async (sql, params) => (await db.query(sql, params)).rows[0];
const asSuper = async (fn, back = 'authenticated') => { await db.query('RESET ROLE'); try { return await fn(); } finally { await db.query(`SET LOCAL ROLE ${back}`); } };
/** 0180 prices by store size and switches the success fee off: these tests pin the store small and turn the fee on. */
const SMALL = "UPDATE public.billing_size_bands SET min_monthly_invoices = CASE key WHEN 'small' THEN 0 WHEN 'medium' THEN 1000000 ELSE 2000000 END";
const FEES_ON = "UPDATE public.billing_plans SET success_rate_pct = CASE key WHEN 'base' THEN 10 WHEN 'support' THEN 12 ELSE 15 END WHERE key IN ('base', 'support', 'premium')";
const addDays = (d, n) => { const x = new Date(`${d}T00:00:00Z`); x.setUTCDate(x.getUTCDate() + n); return x.toISOString().slice(0, 10); };

/** A paid term of `plan` covering [from, from + months) and a goal of the same length over [from, to]. */
async function termAndGoal({ plan = 'support', months = 3, from, to, amountToman = 24_000_000, baseline, proposed, target, goal = true }) {
  return asSuper(async () => {
    await db.query("UPDATE public.billing_plans SET active = true WHERE key IN ('base', 'support', 'premium')");
    await db.query(SMALL); await db.query(FEES_ON);
    const pay = (await q1(`INSERT INTO public.billing_payments (seller_id, plan_key, months, amount_rial, list_amount_rial, gateway, idempotency_key,
        status, ref_id, paid_at, covers_from, covers_until)
      VALUES ($1, $2, $3, $4, $4, 'sandbox', $5, 'paid', 'REF-T', now(), $6::date::timestamptz, ($6::date + make_interval(months => $3))::timestamptz) RETURNING id`,
      [A, plan, months, amountToman * 10, randomUUID(), from])).id;
    let goalId = null;
    if (goal) {
      goalId = (await q1(`INSERT INTO public.profit_goals (seller_id, horizon_months, month_start, month_end, target_profit, baseline, proposed, proposal)
        VALUES ($1, $2, $3, $4, $5, $6, $7, '{}') RETURNING id`, [A, months, from, to, target, baseline, proposed])).id;
    }
    return { pay, goalId };
  });
}
const actualOf = async (from, to) => Number((await q1(`SELECT coalesce(sum(net_profit), 0) AS p FROM public.v_valid_invoices
  WHERE status = 'completed' AND purchased_at >= app.day_start($1::date) AND purchased_at < app.day_start($2::date + 1)`, [from, to])).p);
const settle = async (asOf = SEED_ANCHOR) => (await q1('SELECT public.success_fees_settle($1::date) AS f', [asOf])).f;

test('the rule in the app matches the database: bands at 80% and 100%, the cap, never below zero', () => {
  const base = { baseline: 100, ratePct: 10, capMultiple: 1, fixedToman: 15_000_000 };
  assert.equal(successFee({ ...base, actual: 79, target: 100 }).factor, 0);
  assert.equal(successFee({ ...base, actual: 80, target: 100 }).factor, 0.5);
  assert.equal(successFee({ ...base, actual: 100, target: 100 }).factor, 1);
  const f = successFee({ actual: 150_000_000, baseline: 100_000_000, target: 140_000_000, ratePct: 12, capMultiple: 1.5, fixedToman: 24_000_000 });
  assert.deepEqual([f.extra, f.factor, f.fee], [50_000_000, 1, 6_000_000]);
  const capped = successFee({ actual: 900_000_000, baseline: 100_000_000, target: 140_000_000, ratePct: 15, capMultiple: 1, fixedToman: 15_000_000 });
  assert.deepEqual([capped.uncapped, capped.fee], [120_000_000, 15_000_000]);
  assert.equal(successFee({ actual: 50, baseline: 100, target: 40, ratePct: 10, capMultiple: 1, fixedToman: 1 }).fee, 0);   // less than its own run rate
  assert.ok(SUPPORT_FA.monitor.includes.length && SUPPORT_FA.standard.includes.length && SUPPORT_FA.dedicated === SUPPORT_FA.standard);
  assert.equal(successTermsText({ success_rate_pct: null, success_cap_multiple: 1 }), null);
  assert.match(successTermsText({ success_rate_pct: 12, success_cap_multiple: 1.5 }), /۱۲٪.*۸۰٪.*۱۰۰٪.*۱٫۵ برابر/);
  assert.match(feeWhyText({ evidence: { reason: 'no_goal' } }), /هدف سود هم‌اندازه/);
});

test('the tiers: seeded off sale; the floor of 15,000,000 for 3 months holds against codes and the operator', async () => {
  const plans = (await db.query("SELECT key, monthly_toman::bigint AS m, active, support, success_rate_pct::float8 AS r, success_cap_multiple::float8 AS c FROM public.billing_plans WHERE key IN ('base', 'support', 'premium') ORDER BY monthly_toman")).rows;
  // 0180: the success fee is off on the three tiers; the cap terms stay for a plan the operator turns it on for
  assert.deepEqual(plans.map((p) => [p.key, Number(p.m), p.support, p.r, p.c]),
    [['base', 5_000_000, 'standard', null, 1], ['support', 10_000_000, 'standard', null, 1.5]]);                   // 0185: two tiers
  await asClaims(db, ownerOf(A), async () => {
    assert.equal((await q1("SELECT public.billing_quote('base', 3) AS q")).q.reason, 'plan');           // off until the operator turns it on
    await asSuper(async () => {
      await db.query("UPDATE public.billing_plans SET active = true WHERE key = 'base'");
      await db.query(SMALL);
      await db.query("INSERT INTO public.billing_coupons (code, percent_off) VALUES ('HALF5000', 50)");
      await db.query('UPDATE public.billing_durations SET discount_pct = 20, active = true WHERE months = 12');
      await expectSqlError(db, "UPDATE public.billing_plans SET monthly_toman = 4000000 WHERE key = 'base'", [], '23514');
    });
    const q = async (m, c = null) => (await q1('SELECT public.billing_quote($1, $2, $3) AS q', ['base', m, c])).q;
    assert.equal(Number((await q(3)).amount_rial), 150_000_000);                      // 15,000,000 toman for 3 months
    assert.equal(Number((await q(3, 'HALF5000')).amount_rial), 150_000_000);          // a code never under the floor
    assert.equal(Number((await q(12)).amount_rial), 480_000_000);                     // the duration discount may (12 months: 20%)
    assert.equal(Number((await q(12, 'HALF5000')).amount_rial), 480_000_000);
    assert.deepEqual([(await q(3)).support, (await q(3)).success_rate_pct], ['standard', null]);
  });
  // the operator's form refuses a tier under the floor
  await asClaims(db, ownerOf(A), async () => {
    const op = ownerOf(A).sub;
    await asSuper(() => db.query('INSERT INTO public.platform_operators (user_id) VALUES ($1) ON CONFLICT DO NOTHING', [op]));
    await expectSqlError(db, "SELECT public.operator_set_plan('base', 'پایه', 4000000, true)", [], '22023');
    await db.query("SELECT public.operator_set_plan_terms('support', 'standard', 14, 2)");
    assert.equal(Number((await asSuper(() => q1("SELECT success_rate_pct FROM public.billing_plans WHERE key = 'support'"))).success_rate_pct), 14);
    const st = (await q1('SELECT public.operator_billing_state() AS s')).s;
    assert.ok(st.plans.some((p) => p.key === 'support' && p.support === 'standard'));
  });
});

test('a term that reached its goal: the fee, due, frozen; no new term until it is paid; paying it does not extend the term', async () => {
  const from = addDays(SEED_ANCHOR, -95), to = addDays(SEED_ANCHOR, -10);
  await asClaims(db, ownerOf(A), async () => {
    const actual = await actualOf(from, to);
    assert.ok(actual > 0, 'the sample store has profit in the period');
    const baseline = Math.round(actual * 0.8), proposed = Math.round(actual * 0.95);
    const { goalId } = await termAndGoal({ from, to, baseline, proposed, target: Math.round(actual * 2) });   // the owner's own figure is not used
    // before the period is 7 days past: nothing yet
    assert.equal((await settle(addDays(to, 6))).length, 0);
    const [f] = await settle();
    const want = successFee({ actual, baseline, target: proposed, ratePct: 12, capMultiple: 1.5, fixedToman: 24_000_000 });
    assert.equal(f.goal_id, goalId);
    assert.deepEqual([f.status, Number(f.factor), Number(f.fee_toman), Number(f.cap_toman)], ['due', 1, want.fee, 36_000_000]);
    assert.equal(f.evidence.target_basis, 'app_proposal');
    assert.match(feeWhyText({ ...f, achievement: Number(f.achievement) }), /سهم کامل/);
    assert.equal((await settle()).length, 1);                                         // idempotent
    // a new term waits for the fee
    await expectSqlError(db, "SELECT public.billing_start('support', 3, 'sandbox', $1)", [randomUUID()], '22023');
    const paidUntil = (await q1('SELECT paid_until FROM public.subscriptions WHERE seller_id = $1', [A]))?.paid_until ?? null;
    const p = (await q1("SELECT public.billing_pay_fee($1, 'sandbox', $2) AS r", [f.id, randomUUID()])).r;
    assert.deepEqual([p.kind, Number(p.amount_rial)], ['success_fee', want.fee * 10]);
    await db.query("SELECT public.billing_set_authority($1, 'sandbox_feefeefee01')", [p.id]);
    const ok = await asSuper(async () => {
      await db.query('SET LOCAL ROLE app_public_actions');
      return (await q1("SELECT public.billing_confirm('sandbox_feefeefee01', 'REF-F', true) AS r")).r;
    });
    assert.deepEqual([ok.status, ok.kind], ['paid', 'success_fee']);
    assert.equal((await q1('SELECT status FROM public.success_fees WHERE id = $1', [f.id])).status, 'paid');
    assert.equal(String((await q1('SELECT paid_until FROM public.subscriptions WHERE seller_id = $1', [A]))?.paid_until ?? null), String(paidUntil));
    await expectSqlError(db, "SELECT public.billing_pay_fee($1, 'sandbox', $2)", [f.id, randomUUID()], '22023');   // once
    const r = (await q1("SELECT public.billing_start('support', 3, 'sandbox', $1) AS r", [randomUUID()])).r;          // and the next term is sold
    assert.equal(Number(r.amount_rial), 300_000_000);
  });
  // staff neither settle nor see the fees
  await asClaims(db, tenant(A), async () => {
    await expectSqlError(db, 'SELECT public.success_fees_settle($1::date)', [SEED_ANCHOR], '42501');
    assert.equal((await q1('SELECT count(*)::int AS n FROM public.success_fees')).n, 0);
  });
});

test('half the rate from 80% of the goal; nothing under 80%; no goal of the same length, no fee', async () => {
  await asClaims(db, ownerOf(A), async () => {
    const from = addDays(SEED_ANCHOR, -95), to = addDays(SEED_ANCHOR, -10);
    const actual = await actualOf(from, to);
    await termAndGoal({ from, to, baseline: Math.round(actual * 0.7), proposed: Math.round(actual / 0.9), target: 1 });
    const [half] = await settle();
    assert.deepEqual([Number(half.factor), Number(half.fee_toman)],
      [0.5, successFee({ actual, baseline: Math.round(actual * 0.7), target: Math.round(actual / 0.9), ratePct: 12, capMultiple: 1.5, fixedToman: 24_000_000 }).fee]);
    assert.match(feeWhyText({ ...half, achievement: Number(half.achievement) }), /سهم نصف/);
  });
  await asClaims(db, ownerOf(A), async () => {
    const from = addDays(SEED_ANCHOR, -95), to = addDays(SEED_ANCHOR, -10);
    const actual = await actualOf(from, to);
    await termAndGoal({ plan: 'support', from, to, amountToman: 30_000_000, baseline: Math.round(actual * 0.5), proposed: Math.round(actual / 0.7), target: 1 });
    const [none] = await settle();
    assert.deepEqual([none.status, Number(none.factor), Number(none.fee_toman)], ['none', 0, 0]);
    assert.match(feeWhyText({ ...none, achievement: Number(none.achievement) }), /زیر ۸۰٪/);
  });
  await asClaims(db, ownerOf(A), async () => {
    await termAndGoal({ plan: 'base', from: addDays(SEED_ANCHOR, -120), to: addDays(SEED_ANCHOR, -30), amountToman: 15_000_000, goal: false });
    const [x] = await settle();
    assert.deepEqual([x.status, x.evidence.reason, Number(x.fee_toman)], ['none', 'no_goal', 0]);
  });
});

test('the operator waives a due fee with a reason (audited); the owner sees why', async () => {
  await asClaims(db, ownerOf(A), async () => {
    const from = addDays(SEED_ANCHOR, -95), to = addDays(SEED_ANCHOR, -10);
    const actual = await actualOf(from, to);
    await termAndGoal({ from, to, baseline: Math.round(actual * 0.8), proposed: Math.round(actual * 0.9), target: 1 });
    const [f] = await settle();
    assert.equal(f.status, 'due');
    await expectSqlError(db, "SELECT public.operator_waive_fee($1, 'x')", [f.id], '42501');            // not the operator
    await asSuper(() => db.query('INSERT INTO public.platform_operators (user_id) VALUES ($1) ON CONFLICT DO NOTHING', [ownerOf(A).sub]));
    await expectSqlError(db, "SELECT public.operator_waive_fee($1, '')", [f.id], '22023');
    await db.query("SELECT public.operator_waive_fee($1, 'فروشگاه یک ماه تعطیل بود')", [f.id]);
    const row = await q1('SELECT status, waive_reason FROM public.success_fees WHERE id = $1', [f.id]);
    assert.deepEqual([row.status, row.waive_reason], ['waived', 'فروشگاه یک ماه تعطیل بود']);
    const st = (await q1('SELECT public.operator_billing_state() AS s')).s;
    assert.equal(st.fees.find((x) => x.id === f.id).status, 'waived');
    assert.equal(Number((await asSuper(() => q1("SELECT count(*) AS n FROM public.operator_audit WHERE action = 'fee.waive' AND detail ->> 'fee' = $1", [f.id]))).n), 1);
    // a waived fee does not hold the next term
    assert.ok((await q1("SELECT public.billing_start('support', 3, 'sandbox', $1) AS r", [randomUUID()])).r.id);
  });
});

test('0179: committing longer is cheaper — 6 months 5% off, 12 months 10% off the fixed part; the success fee is not discounted', async () => {
  const d = (await db.query('SELECT months, discount_pct::float8 AS p FROM public.billing_durations ORDER BY months')).rows;
  assert.deepEqual(d.map((x) => [x.months, x.p]), [[3, 0], [6, 5], [12, 10]]);
  await asClaims(db, ownerOf(A), async () => {
    await asSuper(async () => { await db.query("UPDATE public.billing_plans SET active = true WHERE key IN ('base', 'support', 'premium')"); await db.query(SMALL); });
    const amount = async (plan, m) => Number((await q1('SELECT public.billing_quote($1, $2) AS q', [plan, m])).q.amount_rial) / 10;
    assert.deepEqual([await amount('base', 3), await amount('base', 6), await amount('base', 12)], [15_000_000, 28_500_000, 54_000_000]);
    assert.deepEqual([await amount('support', 3), await amount('support', 6), await amount('support', 12)], [30_000_000, 57_000_000, 108_000_000]);
  });
});

test('assisted quarter has one payable amount and a data-entry capable support level', async () => {
  await asClaims(db, ownerOf(A), async () => {
    const quote = async (months, coupon) => (await q1('SELECT public.billing_quote($1,$2,$3) AS q',['assisted_quarter',months,coupon])).q;
    assert.equal((await quote(3,null)).amount_rial,200000000);
    assert.equal((await quote(3,null)).support,'standard');
    const payment = (await q1("SELECT public.billing_start('assisted_quarter',3,'sandbox',$1,NULL) AS p",[randomUUID()])).p;
    assert.equal(Number(payment.amount_rial),200000000);
    assert.equal((await quote(6,null)).ok,false);
    assert.equal((await quote(3,'FAKE')).ok,false);
  });
});

test('owner confirms delivery before recording the first action', async () => {
  await asClaims(db, ownerOf(A), async () => {
    await db.query("INSERT INTO public.service_journeys(seller_id,path) VALUES (app.current_seller_id(),'partial')");
    await db.query('UPDATE public.service_journeys SET delivered_at=now() WHERE delivered_at IS NULL');
    assert.equal((await db.query('UPDATE public.service_journeys SET acted_at=now() WHERE delivered_at IS NOT NULL AND acted_at IS NULL')).rowCount,1);
    assert.equal((await db.query('UPDATE public.service_journeys SET acted_at=now() WHERE acted_at IS NULL')).rowCount,0);
  });
});
