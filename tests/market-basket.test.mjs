// Market Basket (CLAUDE.md §7): metrics, minimum sample size, idempotent job (GR-04).
import { after, before, test } from 'node:test';
import assert from 'node:assert/strict';
import { buildDataset, SEED_ANCHOR, seedUuid } from '../scripts/seed.mjs';
import { asClaims, asRole, client, expectSqlError, tenant, ageSalesData } from './helpers.mjs';

const SELLERS = { negarin: seedUuid('seller:negarin'), arian: seedUuid('seller:arian') };
const DAY = 86_400_000;
// Analysis days end at 00:00 Tehran (migration 0013; Iran has no DST).
const CUTOFF = Date.parse(`${SEED_ANCHOR}T00:00:00+03:30`);
const WINDOW = 180;
const MIN_PAIR = 5;
const ds = buildDataset();
let db;
const rules = {};

before(async () => {
  db = client();
  await db.connect();
  for (const [key, id] of Object.entries(SELLERS)) {
    rules[key] = await asClaims(db, tenant(id), async () =>
      (await db.query('SELECT * FROM public.market_basket_rules($1::date)', [SEED_ANCHOR])).rows
    );
  }
});
after(() => db.end());

/** Independent re-computation from the seed dataset (completed invoices only). */
function expectedCounts(sellerId) {
  const valid = new Set(
    ds.invoices
      .filter((i) => i.seller_id === sellerId && i.status === 'completed')
      .filter((i) => { const t = Date.parse(i.purchased_at); return t < CUTOFF && t >= CUTOFF - WINDOW * DAY; })
      .map((i) => i.id)
  );
  const baskets = new Map();
  for (const it of ds.invoice_items) {
    if (!valid.has(it.invoice_id)) continue;
    if (!baskets.has(it.invoice_id)) baskets.set(it.invoice_id, new Set());
    baskets.get(it.invoice_id).add(it.product_id);
  }
  const item = new Map();
  const pair = new Map();
  for (const b of baskets.values()) {
    for (const a of b) {
      item.set(a, (item.get(a) ?? 0) + 1);
      for (const c of b) if (a !== c) pair.set(`${a}|${c}`, (pair.get(`${a}|${c}`) ?? 0) + 1);
    }
  }
  return { n: baskets.size, item, pair };
}

test('counts, support, confidence and lift match an independent computation', () => {
  for (const [key, sellerId] of Object.entries(SELLERS)) {
    const e = expectedCounts(sellerId);
    assert.equal(rules[key].length, e.pair.size, `${key}: number of pairs`);
    for (const r of rules[key]) {
      const nab = e.pair.get(`${r.antecedent_product_id}|${r.consequent_product_id}`);
      const na = e.item.get(r.antecedent_product_id);
      const nb = e.item.get(r.consequent_product_id);
      assert.equal(r.transactions, e.n);
      assert.deepEqual([r.pair_count, r.antecedent_count, r.consequent_count], [nab, na, nb], `${r.antecedent_sku}=>${r.consequent_sku}`);
      const round = (x, d) => Math.round(x * 10 ** d) / 10 ** d;
      assert.equal(Number(r.support), round(nab / e.n, 6));
      assert.equal(Number(r.confidence), round(nab / na, 6));
      assert.equal(Number(r.lift), round(nab / na / (nb / e.n), 4));
    }
  }
});

test('activation = minimum sample size AND lift > 1', () => {
  for (const key of Object.keys(SELLERS)) {
    for (const r of rules[key]) {
      assert.equal(r.is_active, r.pair_count >= MIN_PAIR && Number(r.lift) > 1, `${r.antecedent_sku}=>${r.consequent_sku}`);
      assert.equal(r.evidence.activation.pair_count_ok, r.pair_count >= MIN_PAIR);
    }
    assert.ok(rules[key].some((r) => !r.is_active && r.pair_count < MIN_PAIR), `${key}: small samples must stay inactive`);
  }
});

test('planted complementary pairs are discovered as strong active rules', () => {
  for (const { seller, antecedent, consequent } of ds.expectations.complements) {
    const r = rules[seller].find((x) => x.antecedent_product_id === antecedent && x.consequent_product_id === consequent);
    assert.ok(r, `${seller}: rule missing`);
    assert.equal(r.is_active, true, `${r.antecedent_sku}=>${r.consequent_sku}`);
    assert.ok(Number(r.lift) > 2, `${r.antecedent_sku}=>${r.consequent_sku} lift ${r.lift}`);
  }
});

test('refresh job is idempotent and writes only the caller tenant', async () => {
  const A = SELLERS.negarin;
  await asClaims(db, tenant(A), async () => {
    // The job runs as app_worker (tenants cannot write the ledger, review F10).
    const refresh = () => asRole(db, 'app_worker', async () =>
      (await db.query("SELECT public.refresh_product_affinity_rules('2026-09-30') AS r")).rows[0].r);
    await ageSalesData(db, A);
    const first = await refresh();
    const second = await refresh();
    assert.equal(first.reused, false);
    assert.equal(second.reused, true);
    assert.equal(second.job_run_id, first.job_run_id);
    const { rows: [c] } = await db.query(
      "SELECT count(*)::int AS n, count(DISTINCT seller_id)::int AS sellers FROM public.product_affinity_rules WHERE as_of = '2026-09-30'"
    );
    const active = (await db.query("SELECT count(*)::int AS n FROM public.market_basket_rules('2026-09-30') WHERE is_active")).rows[0].n;
    assert.equal(c.n, active);
    assert.equal(first.active_rules, active);
    assert.equal(c.sellers, 1);
    const runs = (await db.query("SELECT count(*)::int AS n FROM public.job_runs WHERE idempotency_key = 'market_basket:2026-09-30'")).rows[0].n;
    assert.equal(runs, 1);
  });
  const leaked = await db.query(
    "SELECT count(*)::int AS n FROM public.product_affinity_rules WHERE as_of = '2026-09-30' AND seller_id <> $1", [A]
  );
  assert.equal(leaked.rows[0].n, 0);
});

test('refresh job: worker-only, and refuses to run without a tenant claim', async () => {
  await asClaims(db, { sub: '00000000-0000-4000-8000-000000000003', role: 'authenticated' }, () =>
    expectSqlError(db, "SELECT public.refresh_product_affinity_rules('2026-10-01')", [], '42501'), 'app_worker');
  // and end users cannot run it at all
  await asClaims(db, tenant(SELLERS.negarin), () =>
    expectSqlError(db, "SELECT public.refresh_product_affinity_rules('2026-10-01')", [], '42501'));
});
