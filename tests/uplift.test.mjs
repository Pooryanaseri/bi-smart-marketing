// Migration 0036: uplift analysis and self-correction (PDF §15, §21; GR-06, GR-07, GR-08).
// Synthetic experiments are built inside rolled-back transactions on the dev database.
import { after, before, test } from 'node:test';
import assert from 'node:assert/strict';
import { randomUUID } from 'node:crypto';
import { SEED_ANCHOR, seedUuid } from '../scripts/seed.mjs';
import { asClaims, asRole, client, expectSqlError, ownerOf, tenant } from './helpers.mjs';

const A = seedUuid('seller:negarin');
const B = seedUuid('seller:arian');
const JOB = (seller) => ({ sub: '00000000-0000-0000-0000-00000000a0bd', role: 'authenticated', seller_id: seller });
const AS_OF = SEED_ANCHOR;
let db;

before(async () => { db = client(); await db.connect(); });
after(() => db.end());

const q1 = async (sql, params) => (await db.query(sql, params)).rows[0];
const all = async (sql, params) => (await db.query(sql, params)).rows;
const asWorker = async (seller, fn) => {
  await db.query("SELECT set_config('request.jwt.claims', $1, true)", [JSON.stringify(JOB(seller))]);
  await db.query('SET LOCAL ROLE app_worker');
  try { return await fn(); } finally {
    await db.query('SET LOCAL ROLE authenticated');
    await db.query("SELECT set_config('request.jwt.claims', $1, true)", [JSON.stringify(ownerOf(seller))]);
  }
};
/** only the experiments a test builds count: other campaigns of the dev database are set aside (rolled back) */
const isolate = () => fixture("UPDATE public.campaigns SET status = 'cancelled' WHERE seller_id = $1 AND status IN ('running', 'completed', 'measured')", [A]);
/** test fixtures that the campaign workflow trigger would (rightly) refuse: superuser, triggers off for this one statement */
async function fixture(sql, params) {
  await asRole(db, 'none', async () => {
    await db.query('SET LOCAL session_replication_role = replica');
    try { await db.query(sql, params); } finally { await db.query('SET LOCAL session_replication_role = origin'); }
  });
}

/**
 * A finished experiment: nt treated / nc control new customers of `segment`; the first convT / convC of each group
 * buy once (net profit `profit`) inside the 7-day window. Returns the campaign id.
 */
async function experiment({ objective = 'winback', segment, nt, nc, convT, convC, profit = 100_000, start = '2026-08-01', incentive = 'none', days = 7 }) {
  const id = randomUUID();
  await fixture(
    `INSERT INTO public.campaigns (id, seller_id, name, objective, audience, message, channel, status, starts_at, attribution_window_days,
       incentive_type, incentive_discount_pct)
     VALUES ($1, $2, 'آزمایش', $3, '{"segments": []}', 'سلام', 'sms', 'measured', $4::timestamptz, $5, $6, $7)`,
    [id, A, objective, `${start}T06:00:00Z`, days, incentive, incentive === 'discount' ? 10 : 0]);
  for (const [group, n, conv] of [['treatment', nt, convT], ['control', nc, convC]]) {
    for (let i = 0; i < n; i++) {
      const c = (await q1('INSERT INTO public.customers (code) VALUES ($1) RETURNING id', [`UP-${randomUUID().slice(0, 8)}`])).id;
      await asRole(db, 'none', () => db.query(
        'INSERT INTO public.campaign_assignments (seller_id, campaign_id, customer_id, group_name, bucket, segment) VALUES ($1, $2, $3, $4, 0, $5)',
        [A, id, c, group, segment]));
      if (i < conv) {
        await db.query(`INSERT INTO public.invoices (customer_id, order_number, status, subtotal, total_amount, net_profit, purchased_at)
          VALUES ($1, $2, 'completed', $3::numeric * 3, $3::numeric * 3, $3::numeric, $4::timestamptz + interval '2 days')`,
          [c, `UP-${randomUUID().slice(0, 8)}`, profit, `${start}T06:00:00Z`]);
      }
    }
  }
  return id;
}
const row = (dim, stratum) => q1('SELECT * FROM public.uplift_analysis($1::date, $2) WHERE stratum = $3', [AS_OF, dim, stratum]);

test('pooled uplift = weighted mean of within-campaign differences, with the right standard error', async () => {
  await asClaims(db, ownerOf(A), async () => {
    await isolate();
    const cells = [{ nt: 40, nc: 10, convT: 10, convC: 1 }, { nt: 30, nc: 20, convT: 3, convC: 2 }];
    const ids = [];
    for (const c of cells) ids.push(await experiment({ segment: 'UPL-math', ...c, objective: 'clearance' }));
    const r = await row('objective_segment', 'clearance / UPL-math');
    // one SMS costs cost_per_message_sms per part of the text with its opt-out link (0057)
    const smsCost = Number((await q1(`SELECT DISTINCT m.cost_per_message_sms * app.sms_parts(c.message, m.sms_footer_chars) AS v
      FROM public.campaigns c JOIN public.messaging_settings m ON m.seller_id = c.seller_id WHERE c.id = ANY ($1)`, [ids])).v);
    assert.ok(smsCost >= 100);
    let sw = 0, sd = 0, sv = 0, sdp = 0, svp = 0;
    for (const { nt, nc, convT, convC } of cells) {
      const w = (nt * nc) / (nt + nc), pt = convT / nt, pc = convC / nc;
      const P = 100_000, mt = (convT * P) / nt, mc = (convC * P) / nc;
      const vt = (convT * (P - mt) ** 2 + (nt - convT) * mt ** 2) / (nt - 1), vc = (convC * (P - mc) ** 2 + (nc - convC) * mc ** 2) / (nc - 1);
      sw += w; sd += w * (pt - pc); sv += w * w * (pt * (1 - pt) / nt + pc * (1 - pc) / nc);
      sdp += w * (mt - mc); svp += w * w * (vt / nt + vc / nc);
    }
    const d = sd / sw, se = Math.sqrt(sv) / sw, dp = sdp / sw, sep = Math.sqrt(svp) / sw;
    assert.deepEqual([r.campaigns, r.treated, r.control], [2, 70, 30]);
    assert.ok(Math.abs(Number(r.uplift_pp) - 100 * d) < 0.006, `${r.uplift_pp} vs ${100 * d}`);
    assert.ok(Math.abs(Number(r.uplift_pp_lo) - 100 * (d - 1.96 * se)) < 0.006);
    assert.ok(Math.abs(Number(r.profit_uplift) - dp) <= 1);
    assert.ok(Math.abs(Number(r.profit_uplift_hi) - (dp + 1.96 * sep)) <= 1);
    assert.equal(Number(r.net_per_treated), Math.round(dp - smsCost), 'minus the SMS cost per treated customer');
    // pooling raw counts would give another (Simpson-prone) answer: the weighted estimate is what is reported
    const raw = 100 * (13 / 70 - 3 / 30);
    assert.notEqual(Math.round(Number(r.uplift_pp)), Math.round(raw));
  });
});

test('verdicts; only complete windows; GR-08 for the outcome', async () => {
  await asClaims(db, ownerOf(A), async () => {
    await isolate();
    await experiment({ segment: 'UPL-good', nt: 120, nc: 60, convT: 60, convC: 6 });
    await experiment({ segment: 'UPL-flat', nt: 120, nc: 60, convT: 12, convC: 6 });
    await experiment({ segment: 'UPL-bad', nt: 120, nc: 60, convT: 0, convC: 30, profit: 200_000 });
    await experiment({ segment: 'UPL-few', nt: 5, nc: 3, convT: 5, convC: 0 });
    const v = async (s) => (await row('objective_segment', `winback / ${s}`)).verdict;
    assert.deepEqual([await v('UPL-good'), await v('UPL-flat'), await v('UPL-bad'), await v('UPL-few')],
      ['profitable', 'uncertain', 'unprofitable', 'insufficient']);
    // a campaign still inside its window is not analysed yet
    await experiment({ segment: 'UPL-open', nt: 50, nc: 50, convT: 40, convC: 0, start: '2026-09-28' });
    assert.equal(await row('objective_segment', 'winback / UPL-open'), undefined);
    // a cancelled invoice of a treated customer is no conversion (GR-08)
    const before = await row('objective_segment', 'winback / UPL-flat');
    const t = await q1(`SELECT a.customer_id FROM public.campaign_assignments a JOIN public.customers c ON c.id = a.customer_id
      WHERE a.segment = 'UPL-flat' AND a.group_name = 'treatment' AND NOT EXISTS (SELECT 1 FROM public.invoices i WHERE i.customer_id = a.customer_id) LIMIT 1`);
    await db.query(`INSERT INTO public.invoices (customer_id, order_number, status, subtotal, total_amount, net_profit, purchased_at)
      VALUES ($1, $2, 'cancelled', 900000, 900000, 300000, '2026-08-02T10:00:00Z')`, [t.customer_id, `UP-${randomUUID().slice(0, 8)}`]);
    assert.equal(Number((await row('objective_segment', 'winback / UPL-flat')).uplift_pp), Number(before.uplift_pp));
    await expectSqlError(db, "SELECT * FROM public.uplift_analysis($1::date, 'nope')", [AS_OF], '22023');
  });
});

test('self-correction: a too-optimistic cap and an unprofitable stratum are proposed, once; nothing changes before the owner', async () => {
  await asClaims(db, ownerOf(A), async () => {
    await isolate();
    await asRole(db, 'none', () => db.query('DELETE FROM public.uplift_corrections WHERE seller_id = $1', [A]));
    // incentive campaigns that measured ~0 uplift on large groups
    await experiment({ segment: 'UPL-inc1', nt: 300, nc: 150, convT: 30, convC: 15, incentive: 'discount' });
    await experiment({ segment: 'UPL-inc2', nt: 300, nc: 150, convT: 31, convC: 15, incentive: 'discount', start: '2026-07-01' });
    await experiment({ segment: 'UPL-bad', nt: 120, nc: 60, convT: 0, convC: 30, profit: 200_000 });
    const cap = Number((await q1('SELECT unproven_uplift_cap_pp c FROM public.messaging_settings')).c);
    const inc = await row('incentive_any', 'with_incentive');
    assert.ok(Number(inc.uplift_pp_hi) < cap, 'precondition: measured upper bound below the cap');
    const r1 = await asWorker(A, async () => (await q1('SELECT public.propose_corrections($1::date) AS r', [AS_OF])).r);
    const r2 = await asWorker(A, async () => (await q1('SELECT public.propose_corrections($1::date) AS r', [AS_OF])).r);
    assert.deepEqual([r1.cap_proposals, r1.suppression_proposals >= 1, r2.cap_proposals, r2.suppression_proposals], [1, true, 0, 0]);
    const capRow = await q1("SELECT * FROM public.uplift_corrections WHERE kind = 'uplift_cap'");
    assert.equal(Number(capRow.proposed_value), Math.max(0, Math.floor(Number(inc.uplift_pp_hi))));
    assert.equal(Number((await q1('SELECT unproven_uplift_cap_pp c FROM public.messaging_settings')).c), cap, 'not applied yet');
    const sup = await q1("SELECT * FROM public.uplift_corrections WHERE kind = 'suppress_stratum' AND stratum ->> 'segment' = 'UPL-bad'");
    assert.deepEqual(sup.stratum, { objective: 'winback', segment: 'UPL-bad' });
    for (const role of ['authenticated', 'anon']) {
      assert.equal((await q1("SELECT has_function_privilege($1, 'public.propose_corrections(date)', 'EXECUTE') AS x", [role])).x, false);
    }
  });
});

test('the owner decides: staff cannot, a rejection needs a reason; an applied cap changes the setting (audited)', async () => {
  await asClaims(db, ownerOf(A), async () => {
    await isolate();
    await asRole(db, 'none', () => db.query('DELETE FROM public.uplift_corrections WHERE seller_id = $1', [A]));
    await experiment({ segment: 'UPL-inc1', nt: 300, nc: 150, convT: 30, convC: 15, incentive: 'discount' });
    await experiment({ segment: 'UPL-bad', nt: 120, nc: 60, convT: 0, convC: 30, profit: 200_000 });
    await asWorker(A, () => db.query('SELECT public.propose_corrections($1::date)', [AS_OF]));
    const capRow = await q1("SELECT * FROM public.uplift_corrections WHERE kind = 'uplift_cap'");
    const sup = await q1("SELECT * FROM public.uplift_corrections WHERE kind = 'suppress_stratum' LIMIT 1");
    await db.query("SELECT set_config('request.jwt.claims', $1, true)", [JSON.stringify(tenant(A))]);
    await expectSqlError(db, 'SELECT public.decide_correction($1, true)', [capRow.id], '42501');
    await expectSqlError(db, "UPDATE public.uplift_corrections SET status = 'applied'", [], '42501');
    await db.query("SELECT set_config('request.jwt.claims', $1, true)", [JSON.stringify(ownerOf(A))]);
    await expectSqlError(db, 'SELECT public.decide_correction($1, false)', [capRow.id], '22023');
    assert.equal((await q1("SELECT public.decide_correction($1, true, 'شواهد کافی است') AS r", [capRow.id])).r.status, 'applied');
    assert.equal(Number((await q1('SELECT unproven_uplift_cap_pp c FROM public.messaging_settings')).c), Number(capRow.proposed_value));
    assert.ok((await q1("SELECT count(*)::int n FROM public.audit_log WHERE entity = 'messaging_settings' AND after ->> 'unproven_uplift_cap_pp' IS NOT NULL")).n >= 1);
    await expectSqlError(db, 'SELECT public.decide_correction($1, true)', [capRow.id], '55000');
    const s = (await q1("SELECT public.decide_correction($1, true, 'تأیید') AS r", [sup.id])).r;
    assert.equal(s.status, 'applied');
    const after = await q1("SELECT valid_until = (now() AT TIME ZONE 'Asia/Tehran')::date + 90 AS ok FROM public.uplift_corrections WHERE id = $1", [sup.id]);
    assert.equal(after.ok, true, 'a suppression lasts 90 days from the decision');
  });
});

test('an applied suppression keeps that objective × segment out of new campaigns (reason uplift_suppressed)', async () => {
  await asClaims(db, ownerOf(A), async () => {
    await asRole(db, 'none', () => db.query(`INSERT INTO public.uplift_corrections (seller_id, as_of, kind, stratum, proposed_value, evidence, status, valid_until)
      VALUES ($1, $2, 'suppress_stratum', '{"objective": "winback", "segment": "At Risk"}', 90, '{}', 'applied', $2::date + 90)`, [A, AS_OF]));
    const id = (await q1(`INSERT INTO public.campaigns (name, objective, audience, message, channel)
      VALUES ('آزمون سرکوب', 'winback', '{"segments": ["At Risk", "Churned"]}', 'سلام، مجموعه جدید رسیده است.', 'sms') RETURNING id`)).id;
    await asRole(db, 'app_worker', () => db.query("SELECT app.submit_campaign_at($1, $2::date)", [id, AS_OF]));
    const g = await all(`SELECT segment, group_name, exclusion_reason, count(*)::int n FROM public.campaign_assignments WHERE campaign_id = $1
      GROUP BY 1, 2, 3 ORDER BY 1, 2, 3`, [id]);
    assert.ok(g.some((x) => x.segment === 'At Risk' && x.exclusion_reason === 'uplift_suppressed'), JSON.stringify(g));
    assert.ok(!g.some((x) => x.segment === 'At Risk' && x.group_name !== 'excluded'), 'no At Risk customer is treated or held out');
    // another objective is not affected
    const id2 = (await q1(`INSERT INTO public.campaigns (name, objective, audience, message, channel)
      VALUES ('آزمون دیگر', 'retention', '{"segments": ["At Risk"]}', 'سلام، مجموعه جدید رسیده است.', 'sms') RETURNING id`)).id;
    await asRole(db, 'app_worker', () => db.query("SELECT app.submit_campaign_at($1, $2::date)", [id2, AS_OF]));
    assert.equal((await q1("SELECT count(*)::int n FROM public.campaign_assignments WHERE campaign_id = $1 AND exclusion_reason = 'uplift_suppressed'", [id2])).n, 0);
  });
});

test('expectation vs realized: the gate\'s estimate next to the measured result', async () => {
  await asClaims(db, ownerOf(A), async () => {
    await isolate();
    const id = await experiment({ segment: 'UPL-exp', nt: 40, nc: 10, convT: 8, convC: 1, incentive: 'discount' });
    await fixture(`UPDATE public.campaigns SET risk = '{"incentive_estimate": {"expected_uplift_pp": 10, "expected_delta_net_profit": 500000}}' WHERE id = $1`, [id]);
    await asRole(db, 'app_worker', () => db.query("SELECT app.measure_campaign_at($1, $2::date)", [id, AS_OF]));
    const r = await q1('SELECT * FROM public.expectation_vs_realized($1::date) WHERE campaign_id = $2', [AS_OF, id]);
    const m = await q1("SELECT evidence FROM public.action_outcome_logs WHERE action_type = 'campaign' AND action_id = $1", [id]);
    assert.deepEqual([Number(r.assumed_uplift_pp), Number(r.expected_delta)], [10, 500000]);
    assert.equal(Number(r.realized_delta), Number(m.evidence.delta_net_profit));
    assert.equal(Number(r.realized_uplift_pp), Math.round(10000 * (8 / 40 - 1 / 10)) / 100);
  });
});

test('isolation: B sees none of A\'s corrections or experiments', async () => {
  await asClaims(db, ownerOf(A), async () => {
    await experiment({ segment: 'UPL-iso', nt: 20, nc: 20, convT: 2, convC: 2 });
    await db.query("SELECT set_config('request.jwt.claims', $1, true)", [JSON.stringify(ownerOf(B))]);
    assert.equal(await row('objective_segment', 'winback / UPL-iso'), undefined);
    assert.equal((await q1('SELECT count(*)::int n FROM public.uplift_corrections WHERE seller_id = $1', [A])).n, 0);
  });
});

test('0040: uplift evidence compares within campaigns (no Simpson), uses the 95% lower bound and shrinks to the target window', async () => {
  await asClaims(db, ownerOf(A), async () => {
    await isolate();
    // measured outcomes already in the dev database are set aside (rolled back)
    await fixture("UPDATE public.action_outcome_logs SET outcome = 'insufficient_sample' WHERE seller_id = $1 AND action_type = 'campaign'", [A]);
    const outcome = (id, nt, xt, nc, xc) => fixture(`INSERT INTO public.action_outcome_logs (seller_id, action_id, action_type, outcome, measured_at, evidence)
      VALUES ($1, $2, 'campaign', 'not_positive', now(), $3::jsonb)`,
      [A, id, JSON.stringify({ treatment: { customers: nt, converters: xt }, control: { customers: nc, converters: xc } })]);
    const ev = async (sql, params) => (await asRole(db, 'none', () => q1(`SELECT ${sql} AS e`, params))).e;
    // Simpson: each campaign has the same rate in both groups; summing raw counts would claim +48 pp
    for (const [nt, xt, nc, xc] of [[40, 36, 10, 9], [10, 1, 40, 4]]) {
      await outcome(await experiment({ objective: 'clearance', segment: 'UPL-simpson', nt: 0, nc: 0, convT: 0, convC: 0 }), nt, xt, nc, xc);
    }
    const s = await ev("app.message_uplift_evidence($1, 'clearance', 2)", [A]);
    assert.equal(s.source, 'measured');
    assert.equal(Number(s.measured_uplift_pp), 0);
    assert.equal(Number(s.used_uplift_pp), 0);
    // a point estimate whose interval holds 0 is not used: Δ = 10 pp, SE = 7.07 pp -> lower bound < 0 -> 0
    await outcome(await experiment({ objective: 'retention', segment: 'UPL-lo', nt: 0, nc: 0, convT: 0, convC: 0, days: 21 }), 50, 10, 50, 5);
    const lo = await ev("app.message_uplift_evidence($1, 'retention', 2)", [A]);
    assert.equal(Number(lo.measured_uplift_pp), 10);
    assert.equal(Number(lo.used_uplift_pp), 0);
    // a clear effect over a 21-day window: lower bound 30 - 1.96·5.74 = 18.75 pp; for a 7-day target, × 7/21
    await outcome(await experiment({ objective: 'onboarding', segment: 'UPL-hi', nt: 0, nc: 0, convT: 0, convC: 0, days: 21 }), 100, 40, 100, 10);
    const hi = await ev("app.message_uplift_evidence($1, 'onboarding', 2)", [A]);
    const lb = (0.3 - 1.96 * Math.sqrt(0.4 * 0.6 / 100 + 0.1 * 0.9 / 100)) * 100;
    assert.equal(Number(hi.used_uplift_pp), Number(lb.toFixed(2)));
    assert.equal(Number(hi.measured_window_days), 21);
    const w7 = await ev('app.uplift_for_window($1::jsonb, 7)', [JSON.stringify(hi)]);
    assert.equal(Number(w7.used_uplift_pp), Number((Number(hi.used_uplift_pp) * 7 / 21).toFixed(2)));
    assert.equal(Number(w7.measured_used_uplift_pp), Number(hi.used_uplift_pp));
    // never stretched to a longer window; an unproven default is an assumption and stays
    assert.equal(Number((await ev('app.uplift_for_window($1::jsonb, 60)', [JSON.stringify(hi)])).used_uplift_pp), Number(hi.used_uplift_pp));
    assert.equal(Number((await ev("app.uplift_for_window(app.message_uplift_evidence($1, 'winback', 2), 7)", [A])).used_uplift_pp), 2);
  });
});

test('0040: a campaign is "positive" only when ΔNetProfit and the conversion uplift are both significant', async () => {
  await asClaims(db, ownerOf(A), async () => {
    await isolate();
    const unsure = await experiment({ objective: 'clearance', segment: 'UPL-m1', nt: 20, nc: 20, convT: 4, convC: 1 });
    const sure = await experiment({ objective: 'clearance', segment: 'UPL-m2', nt: 60, nc: 60, convT: 30, convC: 3 });
    const m = async (id) => (await asWorker(A, () => q1('SELECT app.measure_campaign_at($1, $2::date) AS r', [id, AS_OF]))).r;
    const a = await m(unsure), b = await m(sure);
    assert.ok(Number(a.delta_net_profit) > 0, 'the point estimate is positive ...');
    assert.equal(a.outcome, 'not_positive', '... but not significant');
    assert.ok(Number(a.delta_net_profit_95[0]) < 0);
    assert.equal(b.outcome, 'positive');
    assert.ok(Number(b.delta_net_profit_95[0]) > 0 && Number(b.conversion_z_score) >= 1.96);
  });
});
