// Migration 0030: loyalty (PDF §3, §12). Rolled-back transactions on the dev database.
import { after, before, test } from 'node:test';
import assert from 'node:assert/strict';
import { randomUUID } from 'node:crypto';
import { SEED_ANCHOR, seedUuid } from '../scripts/seed.mjs';
import { asClaims, asRole, client, expectSqlError, ownerOf, tenant } from './helpers.mjs';

const A = seedUuid('seller:negarin');
const B = seedUuid('seller:arian');
const JOB = (seller) => ({ sub: '00000000-0000-0000-0000-00000000a0b3', role: 'authenticated', seller_id: seller });
let db;

before(async () => { db = client(); await db.connect(); });
after(() => db.end());

const q1 = async (sql, params) => (await db.query(sql, params)).rows[0];
const key = () => `test-${randomUUID()}`;
/** run the job as the worker, then come back as the owner */
const accrue = async (asOf = SEED_ANCHOR) => {
  await db.query("SELECT set_config('request.jwt.claims', $1, true)", [JSON.stringify(JOB(A))]);
  await db.query('SET LOCAL ROLE app_worker');
  const r = (await q1('SELECT public.accrue_loyalty($1::date) AS r', [asOf])).r;
  await db.query('SET LOCAL ROLE authenticated');
  await db.query("SELECT set_config('request.jwt.claims', $1, true)", [JSON.stringify(ownerOf(A))]);
  return r;
};
const newCustomer = async () => (await q1("INSERT INTO public.customers (code, consent_sms, consent_email) VALUES ($1, true, true) RETURNING id",
  [`LY-${randomUUID().slice(0, 8)}`])).id;
const invoice = async (customer, daysAgo, total, status = 'completed') => (await q1(
  `INSERT INTO public.invoices (customer_id, order_number, status, subtotal, total_amount, net_profit, purchased_at)
   VALUES ($1, $2, $3, $4::numeric, $4::numeric, $4::numeric * 0.3, $5::date - $6::integer) RETURNING id`,
  [customer, `LY-${randomUUID().slice(0, 8)}`, status, total, SEED_ANCHOR, daysAgo])).id;
const account = (c) => q1('SELECT * FROM public.loyalty_accounts WHERE customer_id = $1', [c]);

test('only the worker accrues; it is idempotent; the ledger always balances', async () => {
  for (const role of ['authenticated', 'anon']) {
    assert.equal((await q1("SELECT has_function_privilege($1, 'public.accrue_loyalty(date)', 'EXECUTE') AS x", [role])).x, false);
  }
  await asClaims(db, ownerOf(A), async () => {
    await accrue();
    const again = await accrue();
    assert.deepEqual([again.earned, again.reversed, again.expired], [0, 0, 0]);
    assert.equal((await db.query('SELECT * FROM public.loyalty_audit()')).rows.length, 0);
    assert.equal((await q1('SELECT count(*)::int n FROM public.loyalty_tiers')).n, 3, 'default tiers');
  });
});

test('points: valid completed invoices after the return hold, x the tier multiplier; never cancelled or recent ones', async () => {
  await asClaims(db, ownerOf(A), async () => {
    const c = await newCustomer();
    await invoice(c, 30, 1_234_567);                // 123 points
    await invoice(c, 30, 9_000_000, 'cancelled');   // GR-08: nothing
    await invoice(c, 30, 9_000_000, 'fraudulent');
    await invoice(c, 5, 5_000_000);                 // inside the 14-day hold: not yet
    await accrue();
    const a = await account(c);
    assert.deepEqual([a.points_balance, a.lifetime_points, a.tier], [123, 123, 'bronze']);
    // wallet money is not paid money: no points for it
    const c2 = await newCustomer();
    const inv = await invoice(c2, 30, 1_000_000);
    await db.query('SELECT public.wallet_credit($1, 400000, $2, NULL, $3)', [c2, 'هدیه', key()]);
    await db.query('SELECT public.wallet_debit($1, 400000, $2, $3, $4)', [c2, 'خرید', inv, key()]);
    await accrue();
    assert.equal((await account(c2)).points_balance, 60);
  });
});

test('a returned invoice loses what is left of its points; old points expire', async () => {
  await asClaims(db, ownerOf(A), async () => {
    const c = await newCustomer();
    const inv = await invoice(c, 30, 2_000_000);            // 200
    await invoice(c, 400, 3_000_000);                         // older than 365 days: earned and expired
    const r1 = await accrue();
    assert.ok(r1.expired >= 1);
    assert.equal((await account(c)).points_balance, 200);
    await db.query("UPDATE public.invoices SET status = 'returned' WHERE id = $1", [inv]);
    await accrue();
    const a = await account(c);
    assert.equal(a.points_balance, 0);
    const rev = await q1("SELECT points FROM public.loyalty_transactions WHERE transaction_type = 'reverse' AND source_entity_id = $1", [inv]);
    assert.equal(rev.points, 200);
    assert.equal((await db.query('SELECT * FROM public.loyalty_audit()')).rows.length, 0);
  });
});

test('tiers: upgrade at once with a notice (SMS consent only); downgrade only after the tier expires', async () => {
  await asClaims(db, ownerOf(A), async () => {
    const c = await newCustomer();
    await invoice(c, 40, 2_000_000);
    await accrue();
    assert.equal((await account(c)).tier, 'bronze');
    await invoice(c, 30, 14_000_000);                         // 200 + 1400 = 1600 >= silver 1500
    const r = await accrue();
    assert.ok(r.upgraded >= 1);
    const a = await account(c);
    assert.equal(a.tier, 'silver');
    assert.ok(a.tier_expires_at);
    const notice = await q1("SELECT status, risk_level, reason_metadata_json FROM public.smart_suggestions WHERE customer_id = $1 AND suggestion_type = 'loyalty_upgrade'", [c]);
    assert.deepEqual([notice.status, notice.risk_level, notice.reason_metadata_json.tier], ['approved', 'low', 'silver']);
    assert.equal(Number(notice.reason_metadata_json.qualifying_points), 1600);
    // silver multiplier 1.1 on the next purchase
    await invoice(c, 20, 1_000_000);
    await accrue();
    assert.equal((await account(c)).points_balance, 1600 + 110);
    // the qualifying purchases leave the window, but the tier holds until it expires
    const later = (d) => new Date(Date.parse(`${SEED_ANCHOR}T00:00:00Z`) + d * 86_400_000).toISOString().slice(0, 10);
    await accrue(later(340));
    assert.equal((await account(c)).tier, 'silver');
    await accrue(later(400));
    assert.equal((await account(c)).tier, 'bronze', 'downgraded after tier_expires_at');
    // no consent, no notice
    const quiet = (await q1("INSERT INTO public.customers (code) VALUES ($1) RETURNING id", [`LY-${randomUUID().slice(0, 8)}`])).id;
    await invoice(quiet, 40, 1_000_000);
    await accrue();
    await invoice(quiet, 30, 60_000_000);
    await accrue();
    assert.equal((await account(quiet)).tier, 'gold');
    assert.equal((await q1("SELECT count(*)::int n FROM public.smart_suggestions WHERE customer_id = $1", [quiet])).n, 0);
  });
});

test('redeem: points become wallet credit once; never more than the balance; the minimum applies', async () => {
  await asClaims(db, ownerOf(A), async () => {
    const c = await newCustomer();
    await invoice(c, 30, 5_000_000);       // 500 points
    await accrue();
    await db.query("SELECT set_config('request.jwt.claims', $1, true)", [JSON.stringify(tenant(A))]);   // staff may redeem for the customer
    await expectSqlError(db, 'SELECT public.loyalty_redeem($1, 50, $2)', [c, key()], '22023');
    await expectSqlError(db, 'SELECT public.loyalty_redeem($1, 600, $2)', [c, key()], '23514');
    const k = key();
    const r1 = (await q1('SELECT public.loyalty_redeem($1, 300, $2) AS r', [c, k])).r;
    const r2 = (await q1('SELECT public.loyalty_redeem($1, 300, $2) AS r', [c, k])).r;
    assert.deepEqual([r1.points_balance, r2.duplicate, r2.transaction_id], [200, true, r1.transaction_id]);
    assert.equal(Number((await q1('SELECT balance FROM public.wallet_accounts WHERE customer_id = $1', [c])).balance), 300 * 100);
    assert.equal((await db.query('SELECT * FROM public.loyalty_audit()')).rows.length, 0);
  });
});

test('only the owner changes the program and tiers; staff and other sellers cannot; ledger is append-only', async () => {
  await asClaims(db, ownerOf(A), async () => {
    await accrue();
    await db.query("UPDATE public.loyalty_tiers SET min_points = 1200 WHERE code = 'silver'");
    await db.query("SELECT set_config('request.jwt.claims', $1, true)", [JSON.stringify(tenant(A))]);
    const changed = await db.query("UPDATE public.loyalty_tiers SET min_points = 1 WHERE code = 'gold'");
    assert.equal(changed.rowCount, 0, 'staff: RLS hides the rows from UPDATE');
    await expectSqlError(db, 'UPDATE public.loyalty_accounts SET points_balance = 999999', [], '42501');
    await expectSqlError(db, 'DELETE FROM public.loyalty_transactions', [], '42501');
    const t = await q1('SELECT id FROM public.loyalty_transactions LIMIT 1');
    await asRole(db, 'app_definer', () => expectSqlError(db, 'UPDATE public.loyalty_transactions SET points = 1 WHERE id = $1', [t.id], '42501'));
  });
  await asClaims(db, ownerOf(B), async () => {
    assert.equal((await q1('SELECT count(*)::int n FROM public.loyalty_accounts WHERE seller_id = $1', [A])).n, 0);
  });
});

test('the upgrade notice runs as a retention campaign with an honest text', async () => {
  await asClaims(db, ownerOf(A), async () => {
    await asRole(db, 'none', () => db.query('DELETE FROM public.action_outcome_logs WHERE suggestion_id IS NOT NULL; DELETE FROM public.smart_suggestions'));
    const c = await newCustomer();
    await invoice(c, 40, 2_000_000);
    await accrue();
    await invoice(c, 30, 60_000_000);
    await accrue();
    await db.query("SELECT set_config('request.jwt.claims', $1, true)", [JSON.stringify(JOB(A))]);
    await db.query('SET LOCAL ROLE app_worker');
    const e = (await q1("SELECT public.execute_suggestions($1::date, '2026-10-01T07:00:00Z') AS r", [SEED_ANCHOR])).r;
    await db.query('SET LOCAL ROLE authenticated');
    await db.query("SELECT set_config('request.jwt.claims', $1, true)", [JSON.stringify(ownerOf(A))]);
    assert.ok(e.campaigns_created >= 1);
    const camp = await q1(`SELECT c.objective, c.tone, c.message, c.incentive_type FROM public.campaigns c
      JOIN public.smart_suggestions s ON s.campaign_id = c.id WHERE s.customer_id = $1 AND s.suggestion_type = 'loyalty_upgrade'`, [c]);
    assert.deepEqual([camp.objective, camp.tone, camp.incentive_type], ['retention', 'exclusive', 'none']);
    assert.ok(camp.message.includes('طلایی'), camp.message);
    assert.deepEqual((await q1('SELECT app.message_claims($1) AS r', [camp.message])).r, []);
  });
});

// 0090: the accrual works on whole sets (a first run after an import went through years of invoices row by row)
test('set-based accrual: several invoices of one buyer keep a running balance; a reversal leaves the tier count', async () => {
  await asClaims(db, ownerOf(A), async () => {
    const c = await newCustomer();
    const first = await invoice(c, 60, 1_000_000);      // 100
    await invoice(c, 50, 2_000_000);                     // 200
    await invoice(c, 40, 3_000_000);                     // 300
    const r = await accrue();
    assert.ok(r.earned >= 3);
    const rows = (await db.query(`SELECT points, balance_after FROM public.loyalty_transactions t
      JOIN public.loyalty_accounts a ON a.id = t.loyalty_account_id WHERE a.customer_id = $1 ORDER BY t.seq`, [c])).rows;
    assert.deepEqual(rows.map((x) => [x.points, x.balance_after]), [[100, 100], [200, 300], [300, 600]]);
    await db.query("UPDATE public.invoices SET status = 'returned' WHERE id = $1", [first]);
    await accrue();
    assert.equal((await account(c)).points_balance, 500);
    assert.equal((await db.query('SELECT * FROM public.loyalty_audit()')).rows.length, 0);
    // the reversed-invoice set the accrual checks against: exactly the ledger's reversals, this one included
    await db.query("SELECT set_config('request.jwt.claims', $1, true)", [JSON.stringify(JOB(A))]);
    await db.query('SET LOCAL ROLE app_definer');
    const set = (await q1('SELECT app.loyalty_reversed_invoices($1) AS s', [A])).s;
    const keys = (await db.query("SELECT substr(idempotency_key, 17) AS id FROM public.loyalty_transactions WHERE idempotency_key LIKE 'reverse:invoice:%'")).rows;
    await db.query('SET LOCAL ROLE authenticated');
    await db.query("SELECT set_config('request.jwt.claims', $1, true)", [JSON.stringify(ownerOf(A))]);
    assert.ok(set[first], 'the returned invoice is in the set');
    assert.deepEqual(Object.keys(set).sort(), keys.map((k) => k.id).sort());
  });
  for (const role of ['authenticated', 'anon', 'app_worker']) {
    assert.equal((await q1("SELECT has_function_privilege($1, 'app.loyalty_reversed_invoices(uuid)', 'EXECUTE') AS x", [role])).x, false, role);
  }
  // planned generically: with the store's id, the foreign-key check of each ledger row chose an index on the seller only
  assert.deepEqual((await q1("SELECT proconfig FROM pg_proc WHERE oid = 'public.accrue_loyalty(date)'::regprocedure")).proconfig.sort(),
    ['plan_cache_mode=force_generic_plan', 'search_path=""']);
});

test('store rules cap earned points and cumulative invoice benefits, using the configured conversion rate', async () => {
  await asClaims(db, ownerOf(A), async () => {
    await db.query(`INSERT INTO public.loyalty_programs (seller_id, toman_per_point, point_value_toman,
      min_redeem_points, max_points_per_invoice, max_discount_per_invoice)
      VALUES ($1, 5000, 250, 20, 20, 10000) ON CONFLICT (seller_id) DO UPDATE SET
      toman_per_point = 5000, point_value_toman = 250, min_redeem_points = 20,
      max_points_per_invoice = 20, max_discount_per_invoice = 10000`, [A]);
    const c = await newCustomer();
    const product = await q1('SELECT id FROM public.products WHERE is_active ORDER BY id LIMIT 1');
    const sale = { idempotency_key: key(), customer_id: c, discount_amount: 5001,
      items: [{ product_id: product.id, quantity: 1, unit_price: 50000, discount_amount: 5000 }] };
    const tooMuch = await expectSqlError(db, 'SELECT public.acc_sale($1)', [sale], '23514');
    assert.match(tooMuch.message, /سقف/);
    const id = await invoice(c, 30, 500000);
    await accrue();
    assert.equal((await account(c)).points_balance, 20);
    await db.query('SELECT public.loyalty_redeem($1, 20, $2)', [c, key()]);
    assert.equal(Number((await q1('SELECT balance FROM public.wallet_accounts WHERE customer_id = $1', [c])).balance), 5000);
    await db.query('UPDATE public.invoices SET discount_amount = 7000 WHERE id = $1', [id]);
    const debit = 'SELECT public.wallet_debit($1, $2, $3, $4, $5)';
    await db.query(debit, [c, 3000, 'خرید', id, key()]);
    await expectSqlError(db, debit, [c, 1, 'خرید', id, key()], '23514');
    assert.equal(Number((await q1('SELECT wallet_amount FROM public.invoices WHERE id = $1', [id])).wallet_amount), 3000);
  });
});
