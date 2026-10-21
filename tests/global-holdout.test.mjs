// Migration 0043: global holdout. A stable random share of customers gets no marketing; the total effect of
// marketing is measured against it. Rolled-back transactions on the dev database.
import { after, before, test } from 'node:test';
import assert from 'node:assert/strict';
import { createHash } from 'node:crypto';
import { SEED_ANCHOR, seedUuid } from '../scripts/seed.mjs';
import { asClaims, asRole, clearSuggestions, client, ownerOf, tenant } from './helpers.mjs';

const A = seedUuid('seller:negarin');
const JOB = { sub: '00000000-0000-0000-0000-00000000a0c1', role: 'authenticated', seller_id: A };
let db;
before(async () => { db = client(); await db.connect(); });
after(() => db.end());

const q1 = async (sql, params) => (await db.query(sql, params)).rows[0];
/** independent membership: md5('holdout:seller:customer'), first 32 bits mod 100 < pct */
const inHoldout = (customer, pct) => parseInt(createHash('md5').update(`holdout:${A}:${customer}`).digest('hex').slice(0, 8), 16) % 100 < pct;
const setPct = (pct) => db.query('UPDATE public.messaging_settings SET global_holdout_pct = $1 WHERE seller_id = $2', [pct, A]);
const submit = (id) => asRole(db, 'app_worker', async () => (await q1('SELECT app.submit_campaign_at($1, $2::date) AS r', [id, SEED_ANCHOR])).r);
const campaign = async (name) => (await q1(`INSERT INTO public.campaigns (name, objective, audience, message, channel, control_group_pct, attribution_window_days, incentive_type)
  VALUES ($1, 'retention', '{"segments": []}', 'سلام، مجموعه جدید رسیده است؛ خوشحال می‌شویم سری بزنید.', 'sms', 20, 14, 'none') RETURNING id`, [name])).id;
const assignments = async (id) => (await db.query('SELECT customer_id, group_name, exclusion_reason FROM public.campaign_assignments WHERE campaign_id = $1', [id])).rows;

test('off by default; once on, the same stable customers are held out of every campaign, matching an independent hash', async () => {
  await asClaims(db, ownerOf(A), async () => {
    const c0 = await campaign('بدون holdout');
    await submit(c0);
    const off = await assignments(c0);
    assert.ok(!off.some((a) => a.exclusion_reason === 'global_holdout'), 'off by default');
    await setPct(10);
    const s = await q1('SELECT global_holdout_pct, global_holdout_since FROM public.messaging_settings WHERE seller_id = $1', [A]);
    assert.ok(s.global_holdout_since, 'the period starts when the share is set');
    // the start cannot be moved by hand
    await db.query("UPDATE public.messaging_settings SET global_holdout_since = '2020-01-01' WHERE seller_id = $1", [A]);
    assert.equal((await q1('SELECT global_holdout_since FROM public.messaging_settings WHERE seller_id = $1', [A])).global_holdout_since.toISOString(), s.global_holdout_since.toISOString());
    const c1 = await campaign('holdout یک'), c2 = await campaign('holdout دو');
    await submit(c1); await submit(c2);
    const a1 = await assignments(c1), a2 = await assignments(c2);
    const held = (as) => new Set(as.filter((a) => a.exclusion_reason === 'global_holdout').map((a) => a.customer_id));
    assert.deepEqual([...held(a1)].sort(), [...held(a2)].sort(), 'the same customers in every campaign');
    for (const a of a1) assert.equal(a.exclusion_reason === 'global_holdout', inHoldout(a.customer_id, 10), a.customer_id);
    assert.ok(held(a1).size > 0 && held(a1).size < a1.length * 0.25, `${held(a1).size} of ${a1.length}`);
  });
});

test('no suggestion is made for a held-out customer; staff cannot change the share', async () => {
  await asClaims(db, ownerOf(A), async () => {
    await setPct(20);
    await asRole(db, 'none', () => clearSuggestions(db));
    await db.query("SELECT set_config('request.jwt.claims', $1, true)", [JSON.stringify(JOB)]);
    await asRole(db, 'app_worker', () => db.query('SELECT public.generate_suggestions($1::date)', [SEED_ANCHOR]));
    await db.query("SELECT set_config('request.jwt.claims', $1, true)", [JSON.stringify(ownerOf(A))]);
    const sugg = (await asRole(db, 'none', () => db.query('SELECT DISTINCT customer_id FROM public.smart_suggestions WHERE seller_id = $1 AND customer_id IS NOT NULL', [A]))).rows;
    assert.ok(sugg.length > 0);
    assert.ok(!sugg.some((r) => inHoldout(r.customer_id, 20)), 'held-out customers get no suggestion');
  });
  await asClaims(db, tenant(A), async () => {
    await db.query('UPDATE public.messaging_settings SET global_holdout_pct = 15 WHERE seller_id = $1', [A]);
    assert.notEqual(Number((await q1('SELECT global_holdout_pct FROM public.messaging_settings WHERE seller_id = $1', [A])).global_holdout_pct), 15, 'staff: no row updated (RLS)');
  });
});

test('effect: marketed vs holdout since the start, equal to an independent computation; off and too early are explicit', async () => {
  await asClaims(db, ownerOf(A), async () => {
    assert.equal((await q1('SELECT public.global_holdout_effect($1::date, 30) AS r', [SEED_ANCHOR])).r.status, 'off');
    await setPct(10);
    assert.equal((await q1('SELECT public.global_holdout_effect($1::date, 30) AS r', [SEED_ANCHOR])).r.status, 'too_early');
    // pretend the holdout started 60 days before the anchor (fixture: the trigger would rightly refuse)
    await asRole(db, 'none', async () => {
      await db.query('SET LOCAL session_replication_role = replica');
      await db.query("UPDATE public.messaging_settings SET global_holdout_since = app.day_start($1::date - 60) WHERE seller_id = $2", [SEED_ANCHOR, A]);
      await db.query('SET LOCAL session_replication_role = origin');
    });
    // the seed's ~90 customers: far too few for a verdict (0058: 200 customers and 10 buyers per side)
    const small = (await q1('SELECT public.global_holdout_effect($1::date, 30) AS r', [SEED_ANCHOR])).r;
    assert.equal(small.status, 'insufficient');
    assert.ok(small.needs);
    // add 3000 synthetic customers (rolled back), a quarter of them buying once in the window
    await asRole(db, 'none', () => db.query(`
      WITH c AS (
        INSERT INTO public.customers (seller_id, code, created_at)
        SELECT $1, 'HOLD-' || g, app.day_start($2::date - 90) FROM generate_series(1, 3000) g RETURNING id, code)
      INSERT INTO public.invoices (seller_id, customer_id, order_number, status, subtotal, total_amount, net_profit, purchased_at)
      SELECT $1, c.id, 'HOLD-INV-' || c.code, 'completed', 100000, 100000, 20000, app.day_start($2::date - 10)
      FROM c WHERE substr(c.code, 6)::int % 4 = 0`, [A, SEED_ANCHOR]));
    const r = (await q1('SELECT public.global_holdout_effect($1::date, 30) AS r', [SEED_ANCHOR])).r;
    assert.equal(r.status, 'measured', JSON.stringify(r));
    const rows = (await db.query(`SELECT cu.id, (count(i.id) > 0)::int conv, coalesce(sum(i.net_profit), 0)::float8 profit
      FROM public.customers cu LEFT JOIN public.v_valid_invoices i ON i.customer_id = cu.id AND i.status = 'completed'
        AND i.purchased_at >= app.day_start($1::date - 30) AND i.purchased_at < app.day_start($1::date)
      WHERE cu.created_at < app.day_start($1::date - 30) GROUP BY cu.id`, [SEED_ANCHOR])).rows;
    const h = rows.filter((x) => inHoldout(x.id, 10)), m = rows.filter((x) => !inHoldout(x.id, 10));
    assert.deepEqual([r.holdout, r.marketed], [h.length, m.length]);
    const mean = (xs, k) => xs.reduce((a, x) => a + x[k], 0) / xs.length;
    assert.equal(Number(r.uplift_pp), Number((100 * (mean(m, 'conv') - mean(h, 'conv'))).toFixed(2)));
    assert.equal(Number(r.profit_marketed), Math.round(mean(m, 'profit')));
    assert.ok(['profitable', 'unprofitable', 'uncertain'].includes(r.verdict));
    assert.ok(Number(r.net_lo) <= Number(r.net_per_marketed) && Number(r.net_per_marketed) <= Number(r.net_hi));
  });
});

test('a holdout started after the audience snapshot is honoured at dispatch (0044)', async () => {
  await asClaims(db, ownerOf(A), async () => {
    const id = await campaign('holdout پس از ثبت');
    const r = await submit(id);
    if (r.status === 'pending_approval') await db.query("SELECT public.decide_campaign($1, true, 'بررسی شد')", [id]);
    await asRole(db, 'none', () => db.query('UPDATE public.messaging_settings SET messaging_enabled = true WHERE seller_id = $1', [A]));
    await setPct(20);
    await asRole(db, 'app_worker', () => db.query("SELECT app.dispatch_campaign_at($1, '2026-10-01T07:00:00Z')", [id]));
    const logs = (await db.query('SELECT customer_id, status, suppression_reason FROM public.campaign_logs WHERE campaign_id = $1', [id])).rows;
    assert.ok(logs.length > 0);
    for (const l of logs) {
      assert.equal(l.suppression_reason === 'global_holdout', inHoldout(l.customer_id, 20), l.customer_id);
      if (inHoldout(l.customer_id, 20)) assert.equal(l.status, 'suppressed');
    }
  });
});
