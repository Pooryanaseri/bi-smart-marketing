// Migration 0023: wallet ledger (PDF §3, §12; §21 invariant: wallet transactions are idempotent).
// Rolled-back transactions on the dev database.
import { after, before, test } from 'node:test';
import assert from 'node:assert/strict';
import { randomUUID } from 'node:crypto';
import { seedUuid } from '../scripts/seed.mjs';
import { asClaims, asRole, client, expectSqlError, ownerOf, tenant } from './helpers.mjs';

const A = seedUuid('seller:negarin');
const B = seedUuid('seller:arian');
const JOB = (seller) => ({ sub: '00000000-0000-0000-0000-00000000a0b3', role: 'authenticated', seller_id: seller });
const DAY = 86_400_000;
let db;

before(async () => { db = client(); await db.connect(); });
after(() => db.end());

const q1 = async (sql, params) => (await db.query(sql, params)).rows[0];
const r = async (sql, params) => (await q1(sql, params)).r;
const key = () => `test-${randomUUID()}`;
const inDays = (d) => new Date(Date.now() + d * DAY).toISOString();
const customer = async (seller = A) => (await asRole(db, 'none', () => q1(
  `SELECT c.id FROM public.customers c WHERE c.seller_id = $1 AND c.erased_at IS NULL
      AND NOT EXISTS (SELECT 1 FROM public.wallet_accounts w WHERE w.customer_id = c.id AND w.balance > 0)
    ORDER BY c.code LIMIT 1`, [seller]))).id;   // a customer with no wallet money (the dev DB may hold some)

const credit = (c, amount, expires = null, k = key(), reason = 'هدیه آزمون') =>
  r('SELECT public.wallet_credit($1, $2, $3, $4, $5) AS r', [c, amount, reason, expires, k]);
const debit = (c, amount, k = key(), invoice = null) =>
  r('SELECT public.wallet_debit($1, $2, $3, $4, $5) AS r', [c, amount, 'خرید آزمون', invoice, k]);
const reverse = (tx, k = key()) => r('SELECT public.wallet_reverse($1, $2, $3) AS r', [tx, 'برگشت آزمون', k]);
const balanceOf = async (c) => Number((await q1('SELECT balance FROM public.wallet_accounts WHERE customer_id = $1', [c]))?.balance ?? 0);
const audit = async () => (await db.query('SELECT * FROM public.wallet_audit()')).rows;

test('credit, debit, reversal and refund keep balance = lots = ledger', async () => {
  await asClaims(db, ownerOf(A), async () => {
    const c = await customer();
    const before = await balanceOf(c);
    const c1 = await credit(c, 100_000, inDays(30));
    assert.equal(Number(c1.balance), before + 100_000);
    const d1 = await debit(c, 30_000);
    assert.equal(Number(d1.balance), before + 70_000);
    const back = await reverse(d1.transaction_id);                   // refund into the same lot
    assert.equal(Number(back.balance), before + 100_000);
    const rc = await reverse(c1.transaction_id);                     // take the credit back
    assert.equal(Number(rc.balance), before);
    assert.deepEqual(await audit(), []);
    const kinds = (await db.query(`SELECT t.transaction_type, t.direction FROM public.wallet_transactions t
      JOIN public.wallet_accounts a ON a.id = t.wallet_account_id WHERE a.customer_id = $1 ORDER BY t.seq`, [c])).rows;
    assert.deepEqual(kinds.slice(-4).map((k) => `${k.transaction_type}${k.direction > 0 ? '+' : '-'}`), ['credit+', 'debit-', 'reversal+', 'reversal-']);
  });
});

test('idempotency: the same key returns the original; a different request with that key is refused', async () => {
  await asClaims(db, ownerOf(A), async () => {
    const c = await customer();
    const k = key();
    const first = await credit(c, 50_000, null, k);
    const again = await credit(c, 50_000, null, k);
    assert.equal(again.transaction_id, first.transaction_id);
    assert.equal(again.duplicate, true);
    assert.equal((await q1('SELECT count(*)::int n FROM public.wallet_transactions WHERE idempotency_key = $1', [k])).n, 1);
    await expectSqlError(db, 'SELECT public.wallet_credit($1, $2, $3, NULL, $4)', [c, 60_000, 'دیگر', k], '22023');
    await expectSqlError(db, 'SELECT public.wallet_debit($1, $2, $3, NULL, $4)', [c, 1_000, 'دیگر', k], '22023');
    const dk = key();
    const d1 = await debit(c, 10_000, dk);
    const d2 = await debit(c, 10_000, dk);
    assert.equal(d2.transaction_id, d1.transaction_id);
    assert.equal(Number(d2.balance), Number(d1.balance), 'a retried debit takes the money once');
  });
});

test('debits spend the soonest-expiring credit first and never more than the balance', async () => {
  await asClaims(db, ownerOf(A), async () => {
    const c = await customer();
    const start = await balanceOf(c);
    assert.equal(start, 0, 'precondition: the seed gives no wallet money');
    const never = await credit(c, 40_000, null);
    const late = await credit(c, 40_000, inDays(60));
    const soon = await credit(c, 40_000, inDays(5));
    const d = await debit(c, 60_000);
    const alloc = Object.fromEntries((await db.query(
      'SELECT credit_transaction_id, amount FROM public.wallet_allocations WHERE transaction_id = $1', [d.transaction_id])).rows
      .map((x) => [x.credit_transaction_id, Number(x.amount)]));
    assert.deepEqual(alloc, { [soon.transaction_id]: 40_000, [late.transaction_id]: 20_000 });
    assert.equal(alloc[never.transaction_id], undefined);
    await expectSqlError(db, 'SELECT public.wallet_debit($1, $2, $3, NULL, $4)', [c, start + 120_000, 'زیاد', key()], '23514');
    assert.equal(await balanceOf(c), start + 60_000);
    await expectSqlError(db, 'SELECT public.wallet_debit($1, $2, $3, NULL, $4)', [c, 0, 'صفر', key()], '22023');
  });
});

test('expiry: the nightly job removes what is left of expired credits, once; expired money cannot be spent', async () => {
  for (const role of ['authenticated', 'anon']) {
    assert.equal((await q1("SELECT has_function_privilege($1, 'public.expire_wallet_credits(timestamptz)', 'EXECUTE') AS x", [role])).x, false);
  }
  await asClaims(db, ownerOf(A), async () => {
    const c = await customer();
    const start = await balanceOf(c);
    assert.equal(start, 0, 'precondition: the seed gives no wallet money');
    const lot = await credit(c, 80_000, inDays(3));
    await debit(c, 30_000);
    await db.query("SELECT set_config('request.jwt.claims', $1, true)", [JSON.stringify(JOB(A))]);
    const e1 = await asRole(db, 'app_worker', () => r('SELECT public.expire_wallet_credits($1::timestamptz) AS r', [inDays(4)]));
    assert.deepEqual([e1.accounts, Number(e1.expired_amount)], [1, 50_000]);
    const e2 = await asRole(db, 'app_worker', () => r('SELECT public.expire_wallet_credits($1::timestamptz) AS r', [inDays(4)]));
    assert.equal(Number(e2.expired_amount), 0, 'idempotent');
    await db.query("SELECT set_config('request.jwt.claims', $1, true)", [JSON.stringify(ownerOf(A))]);
    const lotRow = await q1('SELECT remaining_amount FROM public.wallet_transactions WHERE id = $1', [lot.transaction_id]);
    assert.equal(Number(lotRow.remaining_amount), 0);
    const exp = await q1(`SELECT a.amount FROM public.wallet_transactions t JOIN public.wallet_allocations a ON a.transaction_id = t.id
      WHERE t.transaction_type = 'expire' AND a.credit_transaction_id = $1`, [lot.transaction_id]);
    assert.equal(Number(exp.amount), 50_000);
    assert.equal(await balanceOf(c), start, 'the expired 50,000 left the balance');
    await expectSqlError(db, 'SELECT public.wallet_debit($1, $2, $3, NULL, $4)', [c, 1_000, 'منقضی', key()], '23514');
    assert.deepEqual(await audit(), []);
  });
});

test('a refund that lands in an already-expired credit expires at once', async () => {
  await asClaims(db, ownerOf(A), async () => {
    const c = await customer();
    const lot = await credit(c, 20_000, inDays(2));
    const d = await debit(c, 20_000);
    const mid = await balanceOf(c);
    // the credit's deadline passes (backdated by the superuser; the ledger itself forbids it)
    await asRole(db, 'none', async () => {
      await db.query('SET LOCAL session_replication_role = replica');
      await db.query("UPDATE public.wallet_transactions SET expires_at = now() - interval '1 hour' WHERE id = $1", [lot.transaction_id]);
      await db.query('SET LOCAL session_replication_role = origin');
    });
    const back = await reverse(d.transaction_id);
    assert.equal(Number(back.balance), mid, 'nothing spendable came back');
    assert.deepEqual(await audit(), []);
  });
});

test('reversal rules: a partly spent credit gives back only what is left; nothing is reversed twice', async () => {
  await asClaims(db, ownerOf(A), async () => {
    const c = await customer();
    const lot = await credit(c, 50_000, inDays(10));
    await debit(c, 20_000);
    const rv = await reverse(lot.transaction_id);
    const row = await q1('SELECT amount, balance_after FROM public.wallet_transactions WHERE id = $1', [rv.transaction_id]);
    assert.deepEqual([Number(row.amount), Number(row.balance_after)], [30_000, 0]);
    await expectSqlError(db, 'SELECT public.wallet_reverse($1, $2, $3)', [lot.transaction_id, 'دوباره', key()], '22023');
    await expectSqlError(db, 'SELECT public.wallet_reverse($1, $2, $3)', [rv.transaction_id, 'برگشتِ برگشت', key()], '22023');
    assert.deepEqual(await audit(), []);
  });
});

test('who may do what: owner credits and reverses; staff only spends; tenants never write directly', async () => {
  for (const role of ['anon']) {
    for (const fn of ['public.wallet_credit(uuid,numeric,text,timestamptz,text)', 'public.wallet_debit(uuid,numeric,text,uuid,text)']) {
      assert.equal((await q1('SELECT has_function_privilege($1, $2, \'EXECUTE\') AS x', [role, fn])).x, false);
    }
  }
  let creditId;
  await asClaims(db, ownerOf(A), async () => {
    const c = await customer();
    creditId = (await credit(c, 30_000)).transaction_id;
    // every movement is in the audit trail (the owner reads it)
    const a = await q1("SELECT action FROM public.audit_log WHERE entity = 'wallet' AND entity_id = $1", [creditId]);
    assert.equal(a.action, 'wallet.created');
    await db.query("SELECT set_config('request.jwt.claims', $1, true)", [JSON.stringify(tenant(A))]);
    await expectSqlError(db, 'SELECT public.wallet_credit($1, $2, $3, NULL, $4)', [c, 1_000, 'کارمند', key()], '42501');
    await expectSqlError(db, 'SELECT public.wallet_reverse($1, $2, $3)', [creditId, 'کارمند', key()], '42501');
    assert.equal(Number((await debit(c, 1_000)).balance) >= 0, true, 'staff can spend at checkout');
    await expectSqlError(db, 'UPDATE public.wallet_accounts SET balance = 999999999', [], '42501');
    await expectSqlError(db, "INSERT INTO public.wallet_transactions (wallet_account_id, transaction_type, direction, amount, balance_after, reason, source_entity_type, idempotency_key) SELECT id, 'credit', 1, 1, 1, 'xxx', 'manual', 'forged-key-1' FROM public.wallet_accounts LIMIT 1", [], '42501');
    // the ledger is append-only, even for the definer role
    await asRole(db, 'app_definer', () => expectSqlError(db, 'UPDATE public.wallet_transactions SET amount = 1 WHERE id = $1', [creditId], '42501'));
    await asRole(db, 'none', () => expectSqlError(db, 'DELETE FROM public.wallet_transactions WHERE id = $1', [creditId], '42501'));
  });
});

test('another seller sees no wallet of A and cannot spend it', async () => {
  await asClaims(db, ownerOf(A), async () => {
    const c = await customer();
    await credit(c, 10_000);
    await db.query("SELECT set_config('request.jwt.claims', $1, true)", [JSON.stringify(ownerOf(B))]);
    assert.equal((await q1('SELECT count(*)::int n FROM public.wallet_transactions WHERE seller_id = $1', [A])).n, 0);
    await expectSqlError(db, 'SELECT public.wallet_debit($1, $2, $3, NULL, $4)', [c, 1_000, 'نشت', key()], 'P0002');
    await expectSqlError(db, 'SELECT public.wallet_credit($1, $2, $3, NULL, $4)', [c, 1_000, 'نشت', key()], 'P0002');
  });
});
