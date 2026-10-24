// Migration 0116: a seller signs up alone (store after the proven email, 14-day trial), pays through the gateway
// (amount from the database, paid only after verify), and an expired store rests. Rolled back on the dev database.
import { after, before, test } from 'node:test';
import assert from 'node:assert/strict';
import { daysLeft, gatewayFromEnv, gatewayName, zarinpal } from '../src/lib/billing.mjs';
import { tokenHash } from '../src/lib/local-auth.mjs';
import { client, expectSqlError } from './helpers.mjs';

let db;
before(async () => { db = client(); await db.connect(); });
after(() => db.end());
const q1 = async (sql, params) => (await db.query(sql, params)).rows[0];
const H = (s) => tokenHash(s);
async function txn(fn) {
  await db.query('BEGIN');
  try { return await fn(); } finally { await db.query('ROLLBACK'); }
}
async function as(role, claims, fn) {
  await db.query(`SET LOCAL ROLE ${role}`);
  if (claims) await db.query("SELECT set_config('request.jwt.claims', $1, true)", [JSON.stringify(claims)]);
  try { return await fn(); } finally { await db.query('RESET ROLE'); await db.query("SELECT set_config('request.jwt.claims', '', true)"); }
}
const pub = (sql, params) => as('app_public_actions', null, () => q1(sql, params));
/** Signs up a store and proves the email: returns the verify result. */
async function signUp(email, store, ip = 'ip-a', code = '123456') {
  const s = (await pub('SELECT public.local_signup_request($1, $2, $3, $4, $5) AS s', [H(`e:${email}`), email, store, H(code), H(ip)])).s;
  if (s !== 'send') return { request: s };
  return (await pub('SELECT public.local_auth_verify_code($1, $2, $3) AS r', [email, H(code), H(`r:${email}:${Math.random()}`)])).r;
}
const ownerClaims = (v) => ({ sub: v.user_id, role: 'authenticated', seller_id: v.claims.seller_id, seller_role: 'owner' });

test('gateway: the sandbox never in production; Zarinpal request/verify, 101 counts, no answer means ask again', async () => {
  assert.equal(gatewayName({ BILLING_GATEWAY: 'sandbox' }), 'sandbox');
  assert.equal(gatewayName({ BILLING_GATEWAY: 'sandbox', NODE_ENV: 'production' }), null);
  assert.equal(gatewayName({ BILLING_GATEWAY: 'zarinpal' }), null);
  assert.equal(gatewayFromEnv({}), null);
  const M = '11111111-2222-3333-4444-555555555555';
  const calls = [];
  const fake = (data) => async (url, init) => { calls.push({ url: String(url), body: JSON.parse(init.body) }); return new Response(JSON.stringify({ data, errors: [] })); };
  const req = await zarinpal({ merchantId: M, fetchImpl: fake({ code: 100, authority: 'A0000000000000000000000000000012345' }) }).request(4_900_000, 'اشتراک', 'https://app.shop.ir/billing/callback');
  assert.deepEqual(req, { ok: true, authority: 'A0000000000000000000000000000012345', payUrl: 'https://payment.zarinpal.com/pg/StartPay/A0000000000000000000000000000012345' });
  assert.equal(calls[0].url, 'https://payment.zarinpal.com/pg/v4/payment/request.json');
  assert.deepEqual([calls[0].body.merchant_id, calls[0].body.amount, calls[0].body.currency], [M, 4_900_000, 'IRR']);
  assert.deepEqual(await zarinpal({ merchantId: M, fetchImpl: fake({ code: 100, ref_id: 987 }) }).verify('A1234567', 10), { ok: true, refId: '987' });
  assert.deepEqual(await zarinpal({ merchantId: M, fetchImpl: fake({ code: 101, ref_id: 987 }) }).verify('A1234567', 10), { ok: true, refId: '987' });
  const bad = await zarinpal({ merchantId: M, fetchImpl: async () => new Response(JSON.stringify({ data: [], errors: { code: -51, message: 'failed' } })) }).verify('A1234567', 10);
  assert.equal(bad.ok, false);
  assert.equal(bad.retry, undefined);
  const down = await zarinpal({ merchantId: M, fetchImpl: async () => { throw new Error(`connect ECONNRESET ${M}`); } }).verify('A1234567', 10);
  assert.equal(down.retry, true);
  assert.doesNotMatch(down.error, new RegExp(M));
  assert.equal(daysLeft(new Date(Date.now() + 2.5 * 86_400_000).toISOString()), 3);
  assert.equal(daysLeft('2000-01-01'), 0);
});

test('signup: the store, its owner and a 14-day trial exist only after the code; a member signing up again just logs in', async () => {
  await txn(async () => {
    const before = Number((await q1('SELECT count(*) AS n FROM public.sellers')).n);
    // a wrong code creates nothing
    await pub('SELECT public.local_signup_request($1, $2, $3, $4, $5)', [H('e:x'), 'neda@test.ir', 'گل‌فروشی ندا', H('111111'), H('ip-z')]);
    assert.equal((await pub('SELECT public.local_auth_verify_code($1, $2, $3) AS r', ['neda@test.ir', H('000000'), H('r0')])).r.ok, false);
    assert.equal(Number((await q1('SELECT count(*) AS n FROM public.sellers')).n), before);
    const v = (await pub('SELECT public.local_auth_verify_code($1, $2, $3) AS r', ['neda@test.ir', H('111111'), H('r1')])).r;
    assert.equal(v.ok, true);
    assert.equal(v.new_store, true);
    assert.equal(v.claims.seller_role, 'owner');
    const store = await q1('SELECT s.name, sub.plan_key, round(extract(epoch FROM sub.trial_ends_at - now()) / 86400) AS days FROM public.sellers s JOIN public.subscriptions sub ON sub.seller_id = s.id WHERE s.id = $1', [v.claims.seller_id]);
    assert.deepEqual(store, { name: 'گل‌فروشی ندا', plan_key: 'standard', days: '14' });
    assert.equal((await q1("SELECT count(*)::int AS n FROM public.audit_log WHERE seller_id = $1 AND action = 'store.signed_up'", [v.claims.seller_id])).n, 1);
    // again with another store name: a login, not a second store
    const again = await signUp('neda@test.ir', 'فروشگاه دوم', 'ip-z', '222222');
    assert.equal(again.ok, true);
    assert.equal(again.new_store, false);
    assert.equal(again.claims.seller_id, v.claims.seller_id);
    assert.equal(Number((await q1('SELECT count(*) AS n FROM public.sellers')).n), before + 1);
    // the app role reads none of it directly; a bad name is refused in Persian
    await db.query('SET LOCAL ROLE app_public_actions');
    await expectSqlError(db, 'SELECT * FROM public.local_signups', [], '42501');
    await expectSqlError(db, 'SELECT public.local_signup_request($1, $2, $3, $4, $5)', [H('e:y'), 'y@test.ir', ' ', H('1'), null], '22023');
    await db.query('RESET ROLE');
    // 5 new stores a day from one address
    for (let i = 0; i < 4; i++) assert.equal((await pub('SELECT public.local_signup_request($1, $2, $3, $4, $5) AS s', [H(`e:s${i}`), `s${i}@test.ir`, `فروشگاه ${i}`, H('9'), H('ip-y')])).s, 'send');
    await pub('SELECT public.local_signup_request($1, $2, $3, $4, $5) AS s', [H('e:s4'), 's4@test.ir', 'فروشگاه ۴', H('9'), H('ip-y')]);
    assert.equal((await pub('SELECT public.local_signup_request($1, $2, $3, $4, $5) AS s', [H('e:s5'), 's5@test.ir', 'فروشگاه ۵', H('9'), H('ip-y')])).s, 'rate');
  });
});

test('billing: price from the plan, one attempt per key, owner only, paid only through confirm, time adds after the trial', async () => {
  await txn(async () => {
    const v = await signUp('pay@test.ir', 'کیف‌فروشی');
    const owner = ownerClaims(v);
    const start = (key, months = 3) => as('authenticated', owner, () => q1('SELECT public.billing_start($1, $2, $3, $4) AS r', ['standard', months, 'sandbox', key]));
    // not on sale until the operator prices it
    await as('authenticated', owner, () => expectSqlError(db, 'SELECT public.billing_start($1, $2, $3, $4)', ['standard', 1, 'sandbox', 'key-00001'], '22023'));
    await db.query("UPDATE public.billing_plans SET monthly_toman = 490000, active = true WHERE key = 'standard'");
    const a = (await start('key-00001')).r;
    assert.equal(Number(a.amount_rial), 490000 * 3 * 10);
    assert.equal((await start('key-00001')).r.id, a.id);                       // a double click
    await as('authenticated', owner, () => expectSqlError(db, 'SELECT public.billing_start($1, $2, $3, $4)', ['standard', 2, 'sandbox', 'key-00002'], '22023'));
    await as('authenticated', { ...owner, seller_role: undefined, sub: '00000000-0000-0000-0000-0000000000aa' },
      () => expectSqlError(db, 'SELECT public.billing_start($1, $2, $3, $4)', ['standard', 1, 'sandbox', 'key-00003'], '42501'));
    await as('authenticated', owner, () => q1('SELECT public.billing_set_authority($1, $2)', [a.id, 'sandbox_aaaaaaaaaaaa']));
    // the gateway said no: failed, nothing extended
    const b = (await start('key-00004', 1)).r;
    await as('authenticated', owner, () => q1('SELECT public.billing_set_authority($1, $2)', [b.id, 'sandbox_bbbbbbbbbbbb']));
    assert.equal((await pub('SELECT public.billing_confirm($1, $2, $3) AS r', ['sandbox_bbbbbbbbbbbb', null, false])).r.status, 'failed');
    assert.equal((await q1('SELECT paid_until FROM public.subscriptions WHERE seller_id = $1', [owner.seller_id])).paid_until, null);
    // verified: paid, 3 months counted from the end of the trial; a second return changes nothing
    const ok = (await pub('SELECT public.billing_confirm($1, $2, $3) AS r', ['sandbox_aaaaaaaaaaaa', 'REF-1', true])).r;
    assert.equal(ok.status, 'paid');
    const s = await q1(`SELECT paid_until = trial_ends_at + interval '3 months' AS from_trial_end FROM public.subscriptions WHERE seller_id = $1`, [owner.seller_id]);
    assert.equal(s.from_trial_end, true);
    assert.equal((await pub('SELECT public.billing_confirm($1, $2, $3) AS r', ['sandbox_aaaaaaaaaaaa', 'REF-2', true])).r.status, 'paid');
    assert.equal((await q1('SELECT ref_id FROM public.billing_payments WHERE id = $1', [a.id])).ref_id, 'REF-1');
    assert.equal((await pub('SELECT public.billing_confirm($1, $2, $3) AS r', ['sandbox_unknown000', 'X', true])).r.status, 'unknown');
    // the owner sees the store's payments and state; the browser roles cannot write
    const seen = await as('authenticated', owner, async () => ({
      n: (await q1('SELECT count(*)::int AS n FROM public.billing_payments')).n, st: (await q1('SELECT public.subscription_status() AS s')).s.state,
    }));
    assert.deepEqual(seen, { n: 2, st: 'active' });
    await as('authenticated', owner, () => expectSqlError(db, "UPDATE public.subscriptions SET paid_until = now() + interval '9 years'", [], '42501'));
  });
});

test('after the trial: 7 days of grace, then the worker skips the store; operator-made stores are never stopped', async () => {
  await txn(async () => {
    const v = await signUp('late@test.ir', 'لوازم‌التحریر');
    const id = v.claims.seller_id;
    const state = async () => (await q1('SELECT app.subscription_state($1) AS s', [id])).s.state;
    const listed = () => as('app_worker', null, async () => (await db.query('SELECT 1 FROM public.job_active_sellers() WHERE id = $1', [id])).rowCount === 1);
    assert.equal(await state(), 'trial');
    assert.equal(await listed(), true);
    await db.query("UPDATE public.subscriptions SET trial_ends_at = now() - interval '3 days' WHERE seller_id = $1", [id]);
    assert.equal(await state(), 'grace');
    assert.equal(await listed(), true);
    await db.query("UPDATE public.subscriptions SET trial_ends_at = now() - interval '8 days' WHERE seller_id = $1", [id]);
    assert.equal(await state(), 'expired');
    assert.equal(await listed(), false);
    const seeded = (await q1("SELECT id FROM public.sellers WHERE id NOT IN (SELECT seller_id FROM public.subscriptions) LIMIT 1")).id;
    assert.equal((await q1('SELECT app.subscription_state($1) AS s', [seeded])).s.state, 'unmanaged');
  });
});
