// Migration 0042: sample size before launch. submit_campaign_at records the power of the campaign's
// experiment (MDE, planning uplift, audience needed) in campaigns.risk.power. Rolled-back transactions.
import { after, before, test } from 'node:test';
import assert from 'node:assert/strict';
import { SEED_ANCHOR, seedUuid } from '../scripts/seed.mjs';
import { asClaims, asRole, client, ownerOf } from './helpers.mjs';

const A = seedUuid('seller:negarin');
const Z = 1.959964 + 0.841621;
let db;
before(async () => { db = client(); await db.connect(); });
after(() => db.end());

const q1 = async (sql, params) => (await db.query(sql, params)).rows[0];
const submit = (id) => asRole(db, 'app_worker', async () => (await q1('SELECT app.submit_campaign_at($1, $2::date) AS r', [id, SEED_ANCHOR])).r);
async function campaign({ objective = 'clearance', segments = [], customers = null, control = 20, days = 14 } = {}) {
  return (await q1(`INSERT INTO public.campaigns (name, objective, audience, inclusion_rules, message, channel, control_group_pct, attribution_window_days, incentive_type)
    VALUES ('آزمون توان', $1, $2, $3, 'سلام، مجموعه جدید رسیده است؛ خوشحال می‌شویم سری بزنید.', 'sms', $4, $5, 'none') RETURNING id`,
  [objective, { segments }, customers ? { customer_ids: customers } : {}, control, days])).id;
}

test('power: MDE and needed audience follow the formulas; a tiny audience is underpowered, never blocked', async () => {
  await asClaims(db, ownerOf(A), async () => {
    const big = await submit(await campaign());
    assert.equal(big.accepted, true);
    const p = big.power;
    const groups = await q1(`SELECT count(*) FILTER (WHERE group_name = 'treatment')::int t, count(*) FILTER (WHERE group_name = 'control')::int c
      FROM public.campaign_assignments a JOIN public.campaigns k ON k.id = a.campaign_id WHERE k.name = 'آزمون توان'`);
    assert.deepEqual([p.treatment, p.control], [groups.t, groups.c]);
    // no measured clearance campaign in the seed: the planning uplift is the configured assumption
    assert.equal(p.planning_uplift_source, 'assumed');
    const d = Number(p.planning_uplift_pp) / 100, p0 = Math.min(Math.max(Number(p.organic_rate), 0.005), 0.995);
    assert.ok(d > 0);
    const mde = 100 * Z * Math.sqrt(p0 * (1 - p0) * (1 / p.treatment + 1 / p.control));
    assert.ok(Math.abs(Number(p.mde_pp) - mde) < 0.02, `${p.mde_pp} vs ${mde}`);
    const pb = Math.min(Math.max(Number(p.organic_rate) + d / 2, 0.005), 0.995);
    const need = Math.ceil(Z * Z * pb * (1 - pb) * (1 / 0.8 + 1 / 0.2) / (d * d));
    assert.ok(Math.abs(p.needed_audience - need) <= Math.max(1, need * 0.001), `${p.needed_audience} vs ${need} (organic_rate is rounded to 4 places)`);
    assert.equal(p.verdict, mde <= 100 * d ? 'adequate' : 'underpowered');

    // eight customers: an effect of a few points cannot be seen; the campaign is still accepted (advisory)
    const few = (await db.query('SELECT customer_id FROM public.customer_rfm($1::date) ORDER BY customer_id LIMIT 8', [SEED_ANCHOR])).rows.map((r) => r.customer_id);
    const small = await submit(await campaign({ customers: few, control: 50 }));
    assert.equal(small.accepted, true);
    assert.ok(['underpowered', 'no_experiment'].includes(small.power.verdict), small.power.verdict);
    assert.ok(small.power.needed_audience > 8);
    const stored = (await q1("SELECT risk FROM public.campaigns WHERE name = 'آزمون توان' ORDER BY created_at DESC, id LIMIT 1")).risk;
    assert.ok(stored.power, 'recorded on the campaign');
  });
});

test('power: a measured objective plans with the lower 95% bound of its uplift (not the optimistic point estimate)', async () => {
  await asClaims(db, ownerOf(A), async () => {
    // the seed's measured winback campaign: 21-day window, point estimate 14.09 pp (not significant)
    const r = await submit(await campaign({ objective: 'winback', segments: ['At Risk', 'Churned'], days: 7 }));
    const ev = (await asRole(db, 'none', () => q1("SELECT app.message_uplift_evidence($1, 'winback', 2) AS e", [A]))).e;
    if (ev.source !== 'measured') return;   // the dev database may hold no measured winback outcome
    assert.equal(r.power.planning_uplift_source, 'measured_lower_95');
    const pt = Number(ev.treatment.conversion_rate), pc = Number(ev.control.conversion_rate);
    const se = Math.sqrt(pt * (1 - pt) / Number(ev.treatment.customers) + pc * (1 - pc) / Number(ev.control.customers));
    const expected = Math.max(0, Number(ev.measured_uplift_pp) - 196 * se) * Math.min(1, 7 / Number(ev.measured_window_days));
    assert.ok(Math.abs(Number(r.power.planning_uplift_pp) - expected) < 0.01, `${r.power.planning_uplift_pp} vs ${expected}`);
    // not significant: the lower bound is 0, so no effect is expected and none is promised
    if (Number(ev.measured_uplift_pp) - 196 * se <= 0) assert.equal(r.power.verdict, 'no_expected_effect');
  });
});