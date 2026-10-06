// Migration 0035: advanced market basket (significance, stability, availability) and bundles (PDF §7, §18; GR-06, GR-07).
// Rolled-back transactions on the dev database.
import { after, before, test } from 'node:test';
import assert from 'node:assert/strict';
import { randomUUID } from 'node:crypto';
import { SEED_ANCHOR, seedUuid } from '../scripts/seed.mjs';
import { asClaims, asRole, client, expectSqlError, ownerOf, tenant } from './helpers.mjs';

const A = seedUuid('seller:negarin');
const B = seedUuid('seller:arian');
let db;

before(async () => { db = client(); await db.connect(); });
after(() => db.end());

const q1 = async (sql, params) => (await db.query(sql, params)).rows[0];
const key = () => `test-${randomUUID()}`;
const rules = async () => (await db.query('SELECT * FROM public.basket_rule_significance($1::date)', [SEED_ANCHOR])).rows;
const candidates = async () => (await db.query('SELECT * FROM public.bundle_candidates($1::date)', [SEED_ANCHOR])).rows;

/** independent one-sided Fisher test (exact, with BigInt-free log factorials) */
function fisher(a, na, nb, n) {
  const lf = (k) => { let s = 0; for (let i = 2; i <= k; i++) s += Math.log(i); return s; };
  const lc = (x, y) => lf(x) - lf(y) - lf(x - y);
  let p = 0;
  for (let x = Math.max(a, nb - (n - na), 0); x <= Math.min(na, nb); x++) p += Math.exp(lc(na, x) + lc(n - na, nb - x) - lc(n, nb));
  return Math.min(1, p);
}

test('log-gamma and the Fisher test are exact on known values', async () => {
  for (const k of [1, 5, 10, 50, 170]) {
    let lf = 0; for (let i = 2; i <= k; i++) lf += Math.log(i);
    const g = Number((await q1('SELECT app.ln_gamma($1::float8 + 1) AS g', [k])).g);
    assert.ok(Math.abs(g - lf) < 1e-9 * Math.max(1, lf), `ln(${k}!)`);
  }
  assert.ok(Math.abs(Number((await q1('SELECT app.fisher_greater(3, 4, 4, 8) AS p')).p) - 17 / 70) < 1e-12, 'Fisher tea tasting');
  assert.equal(Number((await q1('SELECT app.fisher_greater(0, 10, 10, 100) AS p')).p), 1);
  assert.ok(Math.abs(Number((await q1('SELECT app.fisher_greater(11, 17, 15, 104) AS p')).p) - fisher(11, 17, 15, 104)) < 1e-12);
});

test('significance: exact p, BH q over all pairs, Wilson lift bounds; "significant" means all three thresholds', async () => {
  await asClaims(db, ownerOf(A), async () => {
    const rs = await rules();
    assert.ok(rs.length > 0);
    const m = rs[0].evidence.test.match(/over (\d+) pairs/)[1];
    for (const r of rs) {
      assert.ok(Math.abs(Number(r.p_value) - fisher(r.pair_count, r.antecedent_count, r.consequent_count, r.transactions)) < 2e-6, `${r.antecedent_sku}->${r.consequent_sku}`);
      assert.ok(Number(r.q_value) >= Number(r.p_value) - 1e-6, 'q >= p');
      assert.ok(Number(r.lift_lo) <= Number(r.lift) && Number(r.lift) <= Number(r.lift_hi));
      if (r.significant) {
        assert.ok(r.pair_count >= 5 && Number(r.q_value) <= 0.05 && Number(r.lift_lo) > 1);
      }
      if (r.recommendable) assert.ok(r.significant && r.consequent_on_hand > 0);
    }
    // BH: sorted by p, q never decreases
    const byP = [...new Map(rs.map((r) => [[r.antecedent_product_id, r.consequent_product_id].sort().join(), r])).values()]
      .sort((a, b) => Number(a.p_value) - Number(b.p_value));
    for (let i = 1; i < byP.length; i++) assert.ok(Number(byP[i].q_value) >= Number(byP[i - 1].q_value) - 1e-6);
    assert.ok(Number(m) >= byP.length, 'the family is every pair of products sold, not only pairs seen together');
    // a weak rule the phase-1 engine activates (enough pairs, lift > 1) is not significant here
    const weak = rs.find((r) => r.pair_count >= 5 && Number(r.lift) > 1 && !r.significant);
    assert.ok(weak, 'precondition: at least one weak active rule in the seed');
  });
});

test('never recommend an unavailable or removed product; GR-08 for the counts', async () => {
  await asClaims(db, ownerOf(A), async () => {
    const r = (await rules()).find((x) => x.recommendable);
    const before = await rules();
    // cancelled / fraudulent baskets with the same pair do not count
    const c = (await q1('INSERT INTO public.customers (code) VALUES ($1) RETURNING id', [`BB-${randomUUID().slice(0, 8)}`])).id;
    for (const status of ['cancelled', 'fraudulent']) {
      const inv = (await q1(`INSERT INTO public.invoices (customer_id, order_number, status, subtotal, total_amount, net_profit, purchased_at)
        VALUES ($1, $2, $3, 1, 1, 0, '2026-09-20T09:00:00Z') RETURNING id`, [c, `BB-${randomUUID().slice(0, 8)}`, status])).id;
      for (const p of [r.antecedent_product_id, r.consequent_product_id]) {
        await db.query('INSERT INTO public.invoice_items (invoice_id, product_id, quantity, unit_price, cost_price, net_profit) VALUES ($1, $2, 1, 1, 1, 0)', [inv, p]);
      }
    }
    const again = (await rules()).find((x) => x.antecedent_product_id === r.antecedent_product_id && x.consequent_product_id === r.consequent_product_id);
    assert.equal(again.pair_count, r.pair_count);
    assert.equal(again.transactions, before[0].transactions);
    // the add-on removed from sale: still significant, never recommendable, availability 0
    await db.query('UPDATE public.products SET is_active = false WHERE id = $1', [r.consequent_product_id]);
    const off = (await rules()).find((x) => x.antecedent_product_id === r.antecedent_product_id && x.consequent_product_id === r.consequent_product_id);
    assert.deepEqual([off.significant, off.recommendable, Number(off.availability_factor), Number(off.rank_score)], [true, false, 0, 0]);
    assert.ok(!(await candidates()).some((x) => x.consequent_product_id === r.consequent_product_id), 'no bundle with a removed add-on');
  });
});

test('category rules: the same statistics with categories as items', async () => {
  await asClaims(db, ownerOf(A), async () => {
    const cs = (await db.query('SELECT * FROM public.category_basket_rules($1::date)', [SEED_ANCHOR])).rows;
    assert.ok(cs.length > 0);
    for (const c of cs) {
      assert.ok(Math.abs(Number(c.p_value) - fisher(c.pair_count, c.antecedent_count, c.consequent_count, c.transactions)) < 2e-6);
      assert.equal(c.evidence.level, 'category');
    }
  });
});

test('bundle pricing: ΔNetProfit and break-even uplift per discount level match the formula; the cheapest profitable discount is recommended', async () => {
  await asClaims(db, ownerOf(A), async () => {
    const cs = await candidates();
    assert.ok(cs.length > 0, 'precondition: recommendable pairs');
    const cap = Number((await q1('SELECT unproven_uplift_cap_pp FROM public.messaging_settings')).unproven_uplift_cap_pp) / 100;
    for (const c of cs) {
      const conf = Number(c.confidence), m = Math.max(0, Number(c.consequent_unit_profit)), p = Number(c.consequent_price);
      for (const s of c.ladder) {
        const d = Number(s.discount_pct) / 100;
        assert.equal(Number(s.delta_net_profit_per_a_order_at_cap), Math.round((conf + cap) * (m - d * p) - conf * m));
        if (m > d * p) assert.ok(Math.abs(Number(s.breakeven_uplift_pp) - 100 * conf * d * p / (m - d * p)) < 0.01);
      }
      const best = c.ladder.filter((s) => s.profitable_at_cap).map((s) => Number(s.discount_pct));
      assert.equal(Number(c.recommended_discount_pct), best.length ? Math.min(...best) : 0);
      assert.equal(c.recommendation, best.length ? 'discount_bundle' : 'show_together_no_discount');
    }
    // with no room for unproven uplift, no discount is ever profitable: show together only (GR-06)
    await db.query('UPDATE public.messaging_settings SET unproven_uplift_cap_pp = 0');
    for (const c of await candidates()) assert.deepEqual([Number(c.recommended_discount_pct), c.recommendation], [0, 'show_together_no_discount']);
  });
});

test('offers: a member proposes, a loss-making discount is refused (GR-06), only the owner decides (GR-07)', async () => {
  await asClaims(db, ownerOf(A), async () => {
    await asRole(db, 'none', () => db.query('DELETE FROM public.bundle_offers WHERE seller_id = $1', [A]));
    const c = (await candidates())[0];
    const unprofitable = c.ladder.find((s) => !s.profitable_at_cap);
    await db.query("SELECT set_config('request.jwt.claims', $1, true)", [JSON.stringify(tenant(A))]);       // staff
    if (unprofitable) {
      await expectSqlError(db, 'SELECT public.propose_bundle($1::date, $2, $3, $4, $5)',
        [SEED_ANCHOR, c.antecedent_product_id, c.consequent_product_id, unprofitable.discount_pct, key()], '23514');
    }
    await expectSqlError(db, 'SELECT public.propose_bundle($1::date, $2, $3, 7, $4)', [SEED_ANCHOR, c.antecedent_product_id, c.consequent_product_id, key()], '22023');
    const notPair = (await rules()).find((r) => !r.recommendable);
    await expectSqlError(db, 'SELECT public.propose_bundle($1::date, $2, $3, 0, $4)', [SEED_ANCHOR, notPair.antecedent_product_id, notPair.consequent_product_id, key()], '23514');
    const k = key();
    const p1 = (await q1('SELECT public.propose_bundle($1::date, $2, $3, $4, $5) AS r', [SEED_ANCHOR, c.antecedent_product_id, c.consequent_product_id, c.recommended_discount_pct, k])).r;
    const p2 = (await q1('SELECT public.propose_bundle($1::date, $2, $3, $4, $5) AS r', [SEED_ANCHOR, c.antecedent_product_id, c.consequent_product_id, c.recommended_discount_pct, k])).r;
    assert.deepEqual([p1.status, p2.duplicate, p2.bundle_id], ['proposed', true, p1.bundle_id]);
    await expectSqlError(db, 'SELECT public.propose_bundle($1::date, $2, $3, 0, $4)', [SEED_ANCHOR, c.antecedent_product_id, c.consequent_product_id, key()], '23505');
    await expectSqlError(db, "SELECT public.decide_bundle($1, 'approve')", [p1.bundle_id], '42501');
    await expectSqlError(db, 'UPDATE public.bundle_offers SET status = $1', ['approved'], '42501');
    await db.query("SELECT set_config('request.jwt.claims', $1, true)", [JSON.stringify(ownerOf(A))]);
    await expectSqlError(db, "SELECT public.decide_bundle($1, 'reject')", [p1.bundle_id], '22023');
    assert.equal((await q1("SELECT public.decide_bundle($1, 'approve', 'آزمون') AS r", [p1.bundle_id])).r.status, 'approved');
    await expectSqlError(db, "SELECT public.decide_bundle($1, 'approve')", [p1.bundle_id], '55000');
    await expectSqlError(db, "SELECT public.decide_bundle($1, 'retire')", [p1.bundle_id], '22023');
    assert.equal((await q1("SELECT public.decide_bundle($1, 'retire', 'پایان فصل') AS r", [p1.bundle_id])).r.status, 'retired');
    assert.ok((await q1("SELECT count(*)::int n FROM public.audit_log WHERE entity = 'bundle_offer' AND entity_id = $1", [p1.bundle_id])).n >= 3, 'every step is audited');
  });
});

test('performance: co-purchase rate after vs before approval (pre/post, not incremental); the KPI reports it', async () => {
  await asClaims(db, ownerOf(A), async () => {
    await asRole(db, 'none', () => db.query('DELETE FROM public.bundle_offers WHERE seller_id = $1', [A]));
    const c = (await candidates())[0];
    const id = (await q1('SELECT public.propose_bundle($1::date, $2, $3, 0, $4) AS r', [SEED_ANCHOR, c.antecedent_product_id, c.consequent_product_id, key()])).r.bundle_id;
    await db.query("SELECT public.decide_bundle($1, 'approve', 'آزمون')", [id]);
    await asRole(db, 'none', () => db.query("UPDATE public.bundle_offers SET decided_at = '2026-08-01T00:00:00Z' WHERE id = $1", [id]));
    const p = await q1('SELECT * FROM public.bundle_performance($1::date) WHERE bundle_id = $2', [SEED_ANCHOR, id]);
    const count = (from, to, both) => q1(`SELECT count(DISTINCT i.id)::int n FROM public.v_valid_invoices i
      JOIN public.invoice_items a ON a.invoice_id = i.id AND a.product_id = $3
      ${both ? 'JOIN public.invoice_items b ON b.invoice_id = i.id AND b.product_id = $4' : ''}
      WHERE i.status = 'completed' AND i.purchased_at >= $1::timestamptz AND i.purchased_at < $2::timestamptz`,
      both ? [from, to, c.antecedent_product_id, c.consequent_product_id] : [from, to, c.antecedent_product_id]).then((r) => r.n);
    const end = (await q1("SELECT app.day_start($1::date) AS t", [SEED_ANCHOR])).t;
    const len = Math.min(Date.parse(end) - Date.parse('2026-08-01T00:00:00Z'), 90 * 86_400_000);
    const start = new Date(Date.parse('2026-08-01T00:00:00Z') - len).toISOString();
    assert.deepEqual([p.a_orders_after, p.both_after, p.a_orders_before, p.both_before],
      [await count('2026-08-01T00:00:00Z', end, false), await count('2026-08-01T00:00:00Z', end, true), await count(start, '2026-08-01T00:00:00Z', false), await count(start, '2026-08-01T00:00:00Z', true)]);
    assert.match(p.note, /not incremental/);
    const k = (await q1('SELECT public.kpi_summary($1::date, 30) AS k', [SEED_ANCHOR])).k;
    assert.equal(k.sales.bundle_take_up.available, true);
    assert.equal(Number(k.sales.bundle_take_up.value), Math.round(10000 * p.both_after / p.a_orders_after) / 10000);
  });
});

test('isolation: another seller sees no offer of A and cannot bundle A\'s products', async () => {
  const c = await asClaims(db, ownerOf(A), async () => (await candidates())[0]);
  await asClaims(db, ownerOf(B), async () => {
    assert.equal((await q1('SELECT count(*)::int n FROM public.bundle_offers WHERE seller_id = $1', [A])).n, 0);
    await expectSqlError(db, 'SELECT public.propose_bundle($1::date, $2, $3, 0, $4)', [SEED_ANCHOR, c.antecedent_product_id, c.consequent_product_id, key()], '23514');
    assert.ok((await rules()).every((r) => !r.antecedent_sku.startsWith('NG-')));
  });
});
