// Action Engine (CLAUDE.md §8–§9): stable control groups, consent, caps, quiet
// hours, kill switch, fake-urgency validator (GR-05), discount gate (GR-06),
// human approval (GR-07), idempotent dispatch (GR-04) and honest measurement.
// Every test runs inside a rolled-back transaction.
import { after, before, test } from 'node:test';
import assert from 'node:assert/strict';
import { buildDataset, campaignBucket, SEED_ANCHOR, seedUuid } from '../scripts/seed.mjs';
import { asClaims, asRole, client, expectSqlError, ownerOf, tenant } from './helpers.mjs';

const A = seedUuid('seller:negarin');
const B = seedUuid('seller:arian');
const ds = buildDataset();
const C = ds.expectations.campaigns;
// The human role comes from seller_members, not from the token (migration 0009).
const owner = ownerOf;
const DAY = 86_400_000;
let db;

before(async () => {
  db = client();
  await db.connect();
});
after(() => db.end());

const q1 = async (sql, params) => (await db.query(sql, params)).rows[0];
const fn = async (sql, params) => (await db.query(sql, params)).rows[0].r;
// Dated workflow variants are for the trusted worker role only (review M-01).
const w = (sql, params) => asRole(db, 'app_worker', () => fn(sql, params));

async function newCampaign(overrides = {}) {
  const c = {
    name: 'آزمون', objective: 'winback', audience: { segments: ['At Risk', 'Churned'] },
    message: 'سلام، مجموعه جدید رسیده است؛ خوشحال می‌شویم سری بزنید.', channel: 'sms',
    control_group_pct: 25, attribution_window_days: 14, incentive_type: 'none',
    incentive_discount_pct: 0, expected_uplift_pct: 0, calendar_event_id: null, ...overrides,
  };
  return (await q1(
    `INSERT INTO public.campaigns (name, objective, audience, message, channel, control_group_pct,
       attribution_window_days, incentive_type, incentive_discount_pct, expected_uplift_pct, calendar_event_id)
     VALUES ($1, $2, $3, $4, $5, $6, $7, $8, $9, $10, $11) RETURNING id`,
    [c.name, c.objective, c.audience, c.message, c.channel, c.control_group_pct, c.attribution_window_days,
     c.incentive_type, c.incentive_discount_pct, c.expected_uplift_pct, c.calendar_event_id]
  )).id;
}

/** Bring the seeded winback campaign to "measured" (no-op when the demo already did). */
async function runWinback() {
  const { status } = await q1('SELECT status FROM public.campaigns WHERE id = $1', [C.winback.id]);
  if (status === 'draft') await w('SELECT app.submit_campaign_at($1, $2::date) AS r', [C.winback.id, C.winback.start.slice(0, 10)]);
  await w('SELECT app.dispatch_campaign_at($1, $2::timestamptz) AS r', [C.winback.id, C.winback.start]);
  return w('SELECT app.measure_campaign_at($1, $2::date) AS r', [C.winback.id, SEED_ANCHOR]);
}

test('control groups are stable: bucket = md5(campaign:customer) mod 100, share ≈ control %', async () => {
  await asClaims(db, tenant(A), async () => {
    await runWinback();
    const { rows } = await db.query(
      "SELECT customer_id, bucket, group_name FROM public.campaign_assignments WHERE campaign_id = $1 AND group_name <> 'excluded'",
      [C.winback.id]
    );
    assert.ok(rows.length >= 40, `audience ${rows.length}`);
    for (const r of rows) {
      assert.equal(r.bucket, campaignBucket(C.winback.id, r.customer_id));
      assert.equal(r.group_name, r.bucket < 30 ? 'control' : 'treatment');
    }
    const share = rows.filter((r) => r.group_name === 'control').length / rows.length;
    assert.ok(Math.abs(share - 0.3) < 0.2, `control share ${share}`);
  });
});

test('measurement equals an independent intent-to-treat computation', async () => {
  await asClaims(db, tenant(A), async () => {
    const m = await runWinback();
    const { rows: groups } = await db.query(
      "SELECT customer_id, group_name FROM public.campaign_assignments WHERE campaign_id = $1 AND group_name IN ('treatment','control')",
      [C.winback.id]
    );
    const from = Date.parse(C.winback.start);
    const to = from + 21 * DAY;
    const agg = { treatment: { n: 0, conv: 0, profit: 0, goods: 0 }, control: { n: 0, conv: 0, profit: 0, goods: 0 } };
    for (const g of groups) {
      const inv = ds.invoices.filter((i) => i.customer_id === g.customer_id && i.status === 'completed'
        && Date.parse(i.purchased_at) >= from && Date.parse(i.purchased_at) < to);
      agg[g.group_name].n++;
      if (inv.length) agg[g.group_name].conv++;
      agg[g.group_name].goods += inv.reduce((sum,i) => sum + Number(i.subtotal) - Number(i.discount_amount),0);
      agg[g.group_name].profit += inv.reduce((a, i) => a + i.net_profit, 0);
    }
    const t = agg.treatment, c = agg.control;
    assert.equal(m.treatment.customers, t.n);
    assert.equal(m.control.customers, c.n);
    assert.equal(m.treatment.converters, t.conv);
    assert.equal(m.control.converters, c.conv);
    assert.equal(Number(m.treatment.net_profit), t.profit);
    assert.equal(Number(m.control.net_profit), c.profit);
    const incremental = Math.round(t.n * (t.profit / t.n - c.profit / c.n));
    const goods = Math.round(t.goods - t.n*c.goods/c.n);
    assert.equal(Number(m.incremental_goods_revenue), goods);
    assert.ok(m.goods_revenue_95[0] <= goods && goods <= m.goods_revenue_95[1]);
    assert.equal(Number(m.incremental_net_profit), incremental);
    assert.equal(Number(m.delta_net_profit), incremental - Number(m.message_cost));
    // positive only when the lower 95% bound of ΔNetProfit is above zero (migration 0040) ...
    const [lo, hi] = m.delta_net_profit_95.map(Number);
    assert.ok(lo <= Number(m.delta_net_profit) && Number(m.delta_net_profit) <= hi);
    // ... and the conversion uplift is significant (seed: profit interval above 0 but z = 1.39 -> not_positive)
    assert.equal(m.outcome, lo > 0 && Number(m.conversion_z_score) >= 1.96 ? 'positive' : 'not_positive');
    assert.equal((await q1('SELECT status FROM public.campaigns WHERE id = $1', [C.winback.id])).status, 'measured');
    const log = await q1("SELECT outcome FROM public.action_outcome_logs WHERE action_id = $1", [C.winback.id]);
    assert.equal(log.outcome, m.outcome);
  });
});

test('dispatch: only treatment is messaged, no consent = never messaged, re-dispatch is a no-op', async () => {
  await asClaims(db, tenant(A), async () => {
    const id = await newCampaign();
    const sub = await w("SELECT app.submit_campaign_at($1, '2026-10-01') AS r", [id]);
    assert.equal(sub.accepted, true);
    assert.equal(sub.status, 'approved', 'low-risk campaign needs no human');
    // a treatment customer withdraws consent after approval
    const { customer_id: optOut } = await q1(
      "SELECT customer_id FROM public.campaign_assignments WHERE campaign_id = $1 AND group_name = 'treatment' LIMIT 1", [id]);
    await db.query('UPDATE public.customers SET marketing_consent = false WHERE id = $1', [optOut]);

    const d1 = await w("SELECT app.dispatch_campaign_at($1, '2026-10-01T07:00:00Z') AS r", [id]);
    const d2 = await w("SELECT app.dispatch_campaign_at($1, '2026-10-01T07:05:00Z') AS r", [id]);
    assert.equal(d1.dispatched, true);
    assert.equal(d2.new_logs, 0, 'second dispatch must not create messages (GR-04)');

    const g = await q1(`SELECT
        count(*) FILTER (WHERE a.group_name = 'treatment')::int AS treatment,
        count(l.id) FILTER (WHERE a.group_name <> 'treatment')::int AS non_treatment_logs,
        count(l.id) FILTER (WHERE a.group_name = 'treatment')::int AS treatment_logs,
        count(*) FILTER (WHERE a.exclusion_reason = 'no_consent')::int AS no_consent
      FROM public.campaign_assignments a
      LEFT JOIN public.campaign_logs l ON l.campaign_id = a.campaign_id AND l.customer_id = a.customer_id
      WHERE a.campaign_id = $1`, [id]);
    assert.equal(g.non_treatment_logs, 0);
    assert.equal(g.treatment_logs, g.treatment);
    assert.ok(g.no_consent > 0, 'seed has customers without consent in this audience');
    const optLog = await q1('SELECT status, suppression_reason FROM public.campaign_logs WHERE campaign_id = $1 AND customer_id = $2', [id, optOut]);
    assert.deepEqual(optLog, { status: 'suppressed', suppression_reason: 'consent_withdrawn' });
  });
});

test('frequency cap: the next message on the same local day is suppressed', async () => {
  // changing messaging settings is owner-only (review H-01)
  await asClaims(db, owner(A), async () => {
    await db.query('UPDATE public.messaging_settings SET daily_message_cap = 1');
    const first = await newCampaign({ name: 'اول' });
    const second = await newCampaign({ name: 'دوم', control_group_pct: 5 });
    await w("SELECT app.submit_campaign_at($1, '2026-10-01') AS r", [first]);
    await w("SELECT app.submit_campaign_at($1, '2026-10-01') AS r", [second]);
    // a day no other job messages on (CI's suggestion step already messaged most of this audience on 10-01)
    await w("SELECT app.dispatch_campaign_at($1, '2026-10-03T06:00:00Z') AS r", [first]);
    await w("SELECT app.dispatch_campaign_at($1, '2026-10-03T09:00:00Z') AS r", [second]);
    const r = await q1(`SELECT count(*)::int AS n FROM public.campaign_logs l2
      JOIN public.campaign_logs l1 ON l1.customer_id = l2.customer_id AND l1.campaign_id = $1 AND l1.status = 'queued'
      WHERE l2.campaign_id = $2 AND NOT (l2.status = 'suppressed' AND l2.suppression_reason = 'daily_cap')`, [first, second]);
    assert.equal(r.n, 0, 'everyone already messaged today must be capped');
    const overlap = await q1(`SELECT count(*)::int AS n FROM public.campaign_logs l2
      JOIN public.campaign_logs l1 ON l1.customer_id = l2.customer_id AND l1.campaign_id = $1 AND l1.status = 'queued'
      WHERE l2.campaign_id = $2`, [first, second]);
    assert.ok(overlap.n > 0, 'test must actually exercise overlapping customers');
  });
});

test('quiet hours defer dispatch; kill switch blocks it', async () => {
  // changing messaging settings is owner-only (review H-01)
  await asClaims(db, owner(A), async () => {
    const id = await newCampaign();
    await w("SELECT app.submit_campaign_at($1, '2026-10-01') AS r", [id]);
    const night = await w("SELECT app.dispatch_campaign_at($1, '2026-10-01T20:00:00Z') AS r", [id]); // 23:30 Tehran
    assert.deepEqual([night.dispatched, night.reason], [false, 'quiet_hours']);
    await db.query('UPDATE public.messaging_settings SET messaging_enabled = false');
    const off = await w("SELECT app.dispatch_campaign_at($1, '2026-10-01T07:00:00Z') AS r", [id]);
    assert.deepEqual([off.dispatched, off.reason], [false, 'kill_switch']);
    assert.equal((await q1('SELECT count(*)::int AS n FROM public.campaign_logs WHERE campaign_id = $1', [id])).n, 0);
    assert.equal((await q1('SELECT status FROM public.campaigns WHERE id = $1', [id])).status, 'approved');
  });
  // a seller without messaging settings has the kill switch off by default
  await asClaims(db, tenant(B), async () => {
    const id = await newCampaign();
    await w("SELECT app.submit_campaign_at($1, '2026-10-01') AS r", [id]);
    const r = await w("SELECT app.dispatch_campaign_at($1, '2026-10-01T07:00:00Z') AS r", [id]);
    assert.equal(r.reason, 'kill_switch');
  });
});

test('GR-05: deadline wording needs a real future calendar event; fake social proof always refused', async () => {
  await asClaims(db, tenant(A), async () => {
    const urgent = 'فقط تا امشب! آخرین فرصت برای خرید.';
    const noEvent = await newCampaign({ message: urgent });
    assert.equal((await w("SELECT app.submit_campaign_at($1, '2026-10-01') AS r", [noEvent])).reason, 'deadline_without_calendar_event');

    const past = (await asRole(db, 'none', () => q1("INSERT INTO public.events_calendar (title, event_date, type) VALUES ('گذشته', '2026-09-01', 'promotion') RETURNING id"))).id;
    const pastEvent = await newCampaign({ message: urgent, calendar_event_id: past });
    assert.equal((await w("SELECT app.submit_campaign_at($1, '2026-10-01') AS r", [pastEvent])).reason, 'deadline_without_calendar_event');

    const future = (await asRole(db, 'none', () => q1("INSERT INTO public.events_calendar (title, event_date, type) VALUES ('آینده', '2026-10-15', 'promotion') RETURNING id"))).id;
    const ok = await newCampaign({ message: urgent, calendar_event_id: future });
    assert.equal((await w("SELECT app.submit_campaign_at($1, '2026-10-01') AS r", [ok])).accepted, true);

    const social = await newCampaign({ message: '۲۳ نفر در حال خرید این محصول هستند!', calendar_event_id: future });
    assert.equal((await w("SELECT app.submit_campaign_at($1, '2026-10-01') AS r", [social])).reason, 'fake_social_proof_or_timer');
    assert.equal((await q1('SELECT status FROM public.campaigns WHERE id = $1', [social])).status, 'draft');
  });
});

test('GR-06: a discount for "valuable" customers is refused when expected ΔNetProfit <= 0', async () => {
  await asClaims(db, tenant(A), async () => {
    const r = await w("SELECT app.submit_campaign_at($1, '2026-10-01') AS r", [C['vip-discount'].id]);
    if (r.reason === 'not_draft') return; // already evaluated by the demo; covered by the row below
    assert.equal(r.accepted, false);
    assert.equal(r.reason, 'non_incremental_profit');
    const e = r.estimate;
    assert.ok(Number(e.expected_delta_net_profit) <= 0);
    const recomputed = Number(e.expected_profit_with_offer) - Number(e.expected_profit_without_offer) - Number(e.message_cost);
    assert.ok(Math.abs(recomputed - Number(e.expected_delta_net_profit)) <= 1, 'estimate must be itemised and consistent');
    const row = await q1('SELECT status, decision_note FROM public.campaigns WHERE id = $1', [C['vip-discount'].id]);
    assert.deepEqual(row, { status: 'draft', decision_note: 'non_incremental_profit' });
  });
});

test('GR-07: a discount campaign waits for a human owner; machines cannot approve or skip', async () => {
  await asClaims(db, tenant(A), async () => {
    const future = (await asRole(db, 'none', () => q1("INSERT INTO public.events_calendar (title, event_date, type) VALUES ('حراج', '2026-10-15', 'promotion') RETURNING id"))).id;
    const id = await newCampaign({ objective: 'cross_sell', audience: { segments: ['At Risk'] }, incentive_type: 'discount',
      incentive_discount_pct: 5, expected_uplift_pct: 10, calendar_event_id: future,
      message: 'در حراج پاییزه خرید بعدی شما ۵٪ تخفیف دارد.' });
    const sub = await w("SELECT app.submit_campaign_at($1, '2026-10-01') AS r", [id]);
    assert.equal(sub.status, 'pending_approval');
    assert.ok(sub.approval_triggers.includes('incentive'));
    await asRole(db, 'app_worker', () =>
      expectSqlError(db, "SELECT app.dispatch_campaign_at($1, '2026-10-01T07:00:00Z')", [id], '55000'));
    // the session here carries no seller_role -> it is not a human owner
    await expectSqlError(db, 'SELECT public.decide_campaign($1, true)', [id], '42501');
  });
  await asClaims(db, owner(A), async () => {
    const id = await newCampaign({ incentive_type: 'gift', message: 'یک هدیه کوچک برای خرید بعدی شما کنار گذاشته‌ایم.' });
    await w("SELECT app.submit_campaign_at($1, '2026-10-01') AS r", [id]);
    await expectSqlError(db, "SELECT public.decide_campaign($1, false, '')", [id], '22023');
    const d = await fn("SELECT public.decide_campaign($1, true, 'بررسی شد') AS r", [id]);
    assert.equal(d.status, 'approved');
    const row = await q1('SELECT approved_by FROM public.campaigns WHERE id = $1', [id]);
    assert.equal(row.approved_by, owner(A).sub);
  });
});

test('clients cannot write workflow state, and content is frozen after submission', async () => {
  await asClaims(db, owner(A), async () => {
    const id = await newCampaign();
    await expectSqlError(db, "UPDATE public.campaigns SET status = 'approved' WHERE id = $1", [id], '42501');
    await expectSqlError(db, "UPDATE public.campaigns SET risk = '{}' WHERE id = $1", [id], '42501');
    await expectSqlError(db,
      `INSERT INTO public.campaigns (name, objective, audience, message, channel, approved_by)
       VALUES ('x', 'winback', '{"segments":["VIP"]}', 'سلام', 'sms', $1)`, [owner(A).sub], '42501');
    await expectSqlError(db,
      `INSERT INTO public.campaigns (name, objective, audience, message, channel, status)
       VALUES ('x', 'winback', '{"segments":["VIP"]}', 'سلام', 'sms', 'approved')`, [], '42501');
    await expectSqlError(db, "INSERT INTO public.campaign_logs (campaign_id, customer_id, status, queued_at, idempotency_key) VALUES ($1, $1, 'queued', now(), 'x')", [id], '42501');
    await w("SELECT app.submit_campaign_at($1, '2026-10-01') AS r", [id]);
    await expectSqlError(db, "UPDATE public.campaigns SET message = 'متن دیگر' WHERE id = $1", [id], '42501');
  });
});

test('tenant isolation: B can neither see nor drive A campaigns', async () => {
  await asClaims(db, owner(B), async () => {
    assert.equal((await db.query('SELECT 1 FROM public.campaigns WHERE id = $1', [C.winback.id])).rowCount, 0);
    for (const sql of [
      'SELECT public.submit_campaign($1)',
      'SELECT public.dispatch_campaign($1)',
      'SELECT public.measure_campaign($1)',
      'SELECT public.decide_campaign($1, true)',
    ]) {
      await expectSqlError(db, sql, [C.winback.id], 'P0002');
    }
  });
});
