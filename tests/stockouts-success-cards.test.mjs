// Migration 0197: sales lost to empty shelves (only products whose stock is really tracked), the goal tool of it; the
// success card of a reached goal — percentages only, the name only if the owner says so, revocable, public by code —
// and a store that signs up from a card counted as brought by the card's store (0138). Rolled back.
import { after, before, test } from 'node:test';
import assert from 'node:assert/strict';
import { randomUUID } from 'node:crypto';
import { tokenHash } from '../src/lib/local-auth.mjs';
import { SEED_ANCHOR, seedUuid } from '../scripts/seed.mjs';
import { asClaims, asRole, client, expectSqlError, ownerOf, tenant } from './helpers.mjs';

const A = seedUuid('seller:negarin'), B = seedUuid('seller:arian');
let db;
before(async () => { db = client(); await db.connect(); });
after(() => db.end());
const q1 = async (sql, params) => (await db.query(sql, params)).rows[0];
const asSuper = async (fn) => { await db.query('RESET ROLE'); try { return await fn(); } finally { await db.query('SET LOCAL ROLE authenticated'); } };
const addDays = (d, n) => { const x = new Date(`${d}T00:00:00Z`); x.setUTCDate(x.getUTCDate() + n); return x.toISOString().slice(0, 10); };

/** A product of store A with its stock history and its sales (one unit a day), written as the app would (no triggers). */
async function product({ receipts, saleDays }) {
  const id = randomUUID();
  await db.query("SET session_replication_role = 'replica'");
  try {
    await db.query(`INSERT INTO public.products (id, seller_id, sku, name, cost_price, sale_price) VALUES ($1, $2, $3, 'کالای آزمون', 60000, 100000)`, [id, A, `T197-${id.slice(0, 8)}`]);
    for (const [day, qty] of receipts) {
      await db.query(`INSERT INTO public.inventory_events (seller_id, product_id, event_type, quantity, occurred_at) VALUES ($1, $2, 'receipt', $3, app.day_start($4::date) + interval '9 hours')`, [A, id, qty, day]);
    }
    for (const day of saleDays) {
      const inv = randomUUID();
      await db.query(`INSERT INTO public.invoices SELECT (jsonb_populate_record(NULL::public.invoices, to_jsonb(i) || jsonb_build_object(
          'id', $3::uuid, 'order_number', 'T197-' || $3, 'status', 'completed', 'purchased_at', app.day_start($2::date) + interval '12 hours'))).*
        FROM public.invoices i WHERE i.seller_id = $1 ORDER BY i.id LIMIT 1`, [A, day, inv]);
      await db.query(`INSERT INTO public.invoice_items (seller_id, invoice_id, product_id, quantity, unit_price, cost_price, net_profit) VALUES ($1, $2, $3, 1, 100000, 60000, 40000)`, [A, inv, id]);
      await db.query(`INSERT INTO public.inventory_events (seller_id, product_id, event_type, quantity, occurred_at, source) VALUES ($1, $2, 'sale', -1, app.day_start($3::date) + interval '12 hours', 'invoice')`, [A, id, day]);
    }
  } finally { await db.query("SET session_replication_role = 'origin'"); }
  return id;
}
const days = (from, to) => Array.from({ length: to - from + 1 }, (_, k) => addDays(SEED_ANCHOR, from + k));

test('stock-outs: days out all day × units a day in stock × profit a unit; a product whose stock is not tracked is left out; a goal tool', async () => {
  await asClaims(db, ownerOf(A), async () => {
    // 20 in at day −80, one sold a day to −60 (empty), nothing for 20 days, 30 in at −39, one a day to −20
    const p = await asSuper(() => product({ receipts: [[addDays(SEED_ANCHOR, -80), 20], [addDays(SEED_ANCHOR, -39), 30]], saleDays: [...days(-79, -60), ...days(-39, -20)] }));
    // sold without recorded receipts: the stock goes below zero, so its zeros mean nothing
    const q = await asSuper(() => product({ receipts: [[addDays(SEED_ANCHOR, -70), 2]], saleDays: days(-69, -60) }));
    const rows = (await db.query('SELECT * FROM app.stockout_losses($1::date)', [SEED_ANCHOR])).rows;
    const x = rows.find((r) => r.product_id === p);
    assert.ok(x, 'the empty shelf is found');
    assert.deepEqual([x.out_days, x.in_days, Number(x.units_in), Number(x.unit_profit), x.out_now], [20, 61, 40, 40000, false]);
    assert.equal(Number(x.lost_profit), Math.round(20 * 40 / 61 * 40000));
    assert.equal(new Date(x.last_out).toISOString().slice(0, 10), addDays(SEED_ANCHOR, -40));
    assert.ok(!rows.some((r) => r.product_id === q), 'stock not tracked: left out');
    const r = (await q1('SELECT public.stockout_report($1::date) AS r', [SEED_ANCHOR])).r;
    assert.equal(Number(r.lost_90), rows.reduce((t, y) => t + Number(y.lost_profit), 0));
    assert.equal(r.items.find((i) => i.sku.startsWith('T197-') && Number(i.lost) === Number(x.lost_profit)).out_days, 20);
    const l = (await q1('SELECT public.goal_levers($1::date) AS l', [SEED_ANCHOR])).l;
    const s = l.levers.find((y) => y.key === 'stockouts');
    assert.deepEqual([s.basis, Number(s.lost_90), Number(s.monthly)], ['assumed', Number(r.lost_90), Math.round(Number(r.lost_90) / 3 * 0.5)]);
    assert.equal(Number(s.counted_monthly), Math.round(Number(s.monthly) * 0.25), '«assumed»: a quarter of it in the goal');
    assert.equal(Number(l.monthly_total), l.levers.reduce((t, y) => t + Number(y.monthly), 0), 'in the goal\'s monthly total');
    const card = (await q1('SELECT public.goal_scorecard($1::date, 30) AS c', [SEED_ANCHOR])).c.tools.find((t) => t.key === 'stockouts');
    assert.equal(card.basis, 'not_measured');
  });
  await asClaims(db, tenant(A), () => expectSqlError(db, 'SELECT public.stockout_report($1::date)', [SEED_ANCHOR], '42501'));
});

test('success card: only a reached, ended goal; percentages only; the name only if asked; public by code; revoked at once; owner only', async () => {
  let code;
  await asClaims(db, ownerOf(A), async () => {
    const start = addDays(SEED_ANCHOR, -95), end = addDays(SEED_ANCHOR, -15);
    const actual = Number((await q1(`SELECT coalesce(sum(net_profit), 0) AS p FROM public.v_valid_invoices WHERE status = 'completed'
      AND purchased_at >= app.day_start($1::date) AND purchased_at < app.day_start($2::date + 1)`, [start, end])).p);
    assert.ok(actual > 0);
    const goal = randomUUID(), missed = randomUUID();
    await asSuper(() => db.query(`INSERT INTO public.profit_goals (id, seller_id, horizon_months, month_start, month_end, target_profit, baseline, proposed, proposal)
      VALUES ($1, $3, 3, $4, $5, $6, $7, 1, '{}'), ($2, $3, 1, $8, $5, 1e11, 1, 1, '{}')`,
      [goal, missed, A, start, end, Math.round(actual * 0.8), Math.round(actual * 0.7), addDays(end, -29)]));
    const c = (await q1('SELECT public.success_card_candidates($1::date) AS c', [SEED_ANCHOR])).c;
    const g = c.find((x) => x.goal_id === goal);
    assert.ok(g && !c.some((x) => x.goal_id === missed), 'only reached goals');
    assert.equal(Number(g.achieved_pct), Math.round(actual / Math.round(actual * 0.8) * 1000) / 10);
    await expectSqlError(db, 'SELECT public.create_success_card($1, false)', [missed], '22023');
    code = (await q1('SELECT public.create_success_card($1, false) AS c', [goal])).c;
    assert.match(code, /^[0-9A-Za-z]{10}$/);
    const page = await asRole(db, 'app_public_actions', async () => (await q1('SELECT public.success_card_page($1) AS p', [code])).p, 'none');
    assert.equal(page.store, null, 'no name unless asked');
    assert.deepEqual([Number(page.achieved_pct), Number(page.growth_pct)], [Number(g.achieved_pct), Number(g.growth_pct)]);
    assert.ok(!JSON.stringify(page).includes(String(Math.round(actual))), 'no amounts');
    assert.equal((await q1('SELECT public.create_success_card($1, true) AS c', [goal])).c, code, 'the same card, now with the name');
    const named = await asRole(db, 'app_public_actions', async () => (await q1('SELECT public.success_card_page($1) AS p', [code])).p, 'none');
    assert.equal(named.store, (await q1('SELECT name FROM public.sellers WHERE id = $1', [A])).name);
    // the card's link brings a store: counted for this store (0138)
    const H = (s) => tokenHash(s);
    await asSuper(async () => {
      const verifier='scrypt$131072$8$1$'+'a'.repeat(32)+'$'+'b'.repeat(64);
      await asRole(db,'app_public_actions',()=>q1('SELECT public.local_password_signup(NULL,$1,$2,$3,$4,$5,$6)',['card@test.ir','فروشگاه از کارنامه','other',verifier,H('card'),H('ip:card')]),'none');
      const lookup=(await asRole(db,'app_public_actions',()=>q1('SELECT public.local_password_lookup($1,$2,NULL) AS r',['card@test.ir',H('card')]),'none')).r;
      const v=(await asRole(db,'app_public_actions',()=>q1('SELECT public.local_password_start($1,$2,$3,NULL,NULL,NULL,NULL) AS r',[lookup.user_id,verifier,H('r:card')]),'none')).r;
      const owner = { sub: v.user_id, role: 'authenticated', seller_id: v.claims.seller_id, seller_role: 'owner' };
      await db.query('SET LOCAL ROLE authenticated');
      await db.query("SELECT set_config('request.jwt.claims', $1, true)", [JSON.stringify(owner)]);
      assert.equal((await q1("SELECT public.record_store_referral('w', $1) AS s", [code])).s, 'retired');
      await db.query('RESET ROLE');
      assert.equal(await q1('SELECT id FROM public.store_referrals WHERE referred_seller_id=$1',[owner.seller_id]), undefined);
    });
    await db.query("SELECT set_config('request.jwt.claims', $1, true)", [JSON.stringify(ownerOf(A))]);
    await db.query('SELECT public.revoke_success_card($1)', [code]);
    assert.equal(await asRole(db, 'app_public_actions', async () => (await q1('SELECT public.success_card_page($1) AS p', [code])).p, 'none'), null, 'revoked: gone');
  });
  await asClaims(db, tenant(A), async () => {
    await expectSqlError(db, 'SELECT public.success_card_candidates($1::date)', [SEED_ANCHOR], '42501');
    await expectSqlError(db, 'SELECT public.create_success_card($1, false)', [randomUUID()], '42501');
  });
  await asClaims(db, ownerOf(B), async () => {
    assert.equal((await q1('SELECT count(*)::int n FROM public.success_cards')).n, 0, 'another store sees none');
  });
  for (const role of ['authenticated', 'anon']) {
    assert.equal((await q1("SELECT has_function_privilege($1, 'public.success_card_page(text)', 'EXECUTE') AS x", [role])).x, false, role);
  }
});
