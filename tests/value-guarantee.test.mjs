import { provisionCoach } from './helpers.mjs';
import { legacyBillingTransaction } from './legacy-billing.mjs';
// Migration 0139: what the app brought next to the operator's price, and the money-back guarantee on the operator's
// own terms (per plan): free months, once, only for a store that used the app and still got less than it paid.
import { after, before, test } from 'node:test';
import assert from 'node:assert/strict';
import { tokenHash } from '../src/lib/local-auth.mjs';
import { client, expectSqlError } from './helpers.mjs';

let db;
before(async () => { db = client(); await db.connect(); });
after(() => db.end());
const q1 = async (sql, params) => (await db.query(sql, params)).rows[0];
const H = (s) => tokenHash(s);
async function as(role, claims, fn) {
  await db.query(`SET LOCAL ROLE ${role}`);
  if (claims) await db.query("SELECT set_config('request.jwt.claims', $1, true)", [JSON.stringify(claims)]);
  try { return await fn(); } finally { await db.query('RESET ROLE'); await db.query("SELECT set_config('request.jwt.claims', '', true)"); }
}
const pub = (sql, params) => as('app_public_actions', null, () => q1(sql, params));
async function signUp(email, store) {
  const verifier='scrypt$131072$8$1$'+'a'.repeat(32)+'$'+'b'.repeat(64);
  assert.equal((await q1('SELECT public.local_password_signup(NULL,$1,$2,$3,$4,$5,$6) AS s',[email,store,'other',verifier,H(email),H(email+'ip')])).s,'ok');
  const lookup=(await pub('SELECT public.local_password_lookup($1,$2,NULL) AS r',[email,H(email)])).r;
  const v=(await pub('SELECT public.local_password_start($1,$2,$3,NULL,NULL,NULL,NULL) AS r',[lookup.user_id,verifier,H(email+'refresh')])).r;
  return { sub: v.user_id, role: 'authenticated', seller_id: v.claims.seller_id, seller_role: 'owner' };
}

test('value next to the operator\'s price; the guarantee: operator terms, a window, too few actions, eligible, once', async () => {
  return legacyBillingTransaction(db,async()=> {
    const owner = await signUp('guarantee@test.ir', 'فروشگاه ضمانت');
    const opUser = (await q1("INSERT INTO public.local_users (email) VALUES ('op2@test.ir') RETURNING id")).id;
    await db.query("INSERT INTO public.seller_members (seller_id, user_id, role, status) VALUES ($1, $2, 'owner', 'active')", [owner.seller_id, opUser]);
    const op = { ...owner, sub: opUser };
    await as('authenticated', owner, () => expectSqlError(db, "SELECT public.operator_set_guarantee('standard', 90, 3, 1)", [], '42501'));
    await db.query('INSERT INTO public.platform_operators (user_id) VALUES ($1)', [opUser]);
    await as('authenticated', op, () => db.query("SELECT public.operator_set_plan('standard', 'اشتراک کامل', 450000, true)"));

    const v = (await as('authenticated', owner, () => q1('SELECT public.value_report() AS r'))).r;
    assert.equal(Number(v.price_month), 450000, 'the operator\'s price');
    assert.ok('profit_30' in v && 'measured_30' in v);

    assert.equal((await as('authenticated', owner, () => q1('SELECT public.guarantee_status() AS g'))).g.state, 'off', 'no guarantee until the operator sets one');
    await as('authenticated', op, () => db.query("SELECT public.operator_set_guarantee('standard', 90, 3, 1)"));
    assert.equal((await as('authenticated', owner, () => q1('SELECT public.guarantee_status() AS g'))).g.state, 'not_paid');

    const pay = (await as('authenticated', owner, () => q1("SELECT public.billing_start('standard', 3, 'sandbox', 'g-pay-00001') AS r"))).r;
    await as('authenticated', owner, () => q1("SELECT public.billing_set_authority($1, 'sandbox_gggggggggggg')", [pay.id]));
    await pub("SELECT public.billing_confirm('sandbox_gggggggggggg', 'REF-G', true)");
    const supporter = (await as('authenticated', owner, () => provisionCoach(db,'09120000987').then(id=>({id:id})))).id;
    await as('authenticated', { ...owner, sub: supporter, seller_role: 'support' },
      () => q1('SELECT public.support_activate_subscription($1)', [pay.id]));
    let g = (await as('authenticated', owner, () => q1('SELECT public.guarantee_status() AS g'))).g;
    assert.equal(g.state, 'running');
    assert.equal(Number(g.paid), 450000 * 3);
    assert.equal(g.months, 3);

    // the window is over: the store did not use the app enough -> no guarantee
    await db.query("UPDATE public.billing_payments SET paid_at = now() - interval '95 days' WHERE id = $1", [pay.id]);
    g = (await as('authenticated', owner, () => q1('SELECT public.guarantee_status() AS g'))).g;
    assert.equal(g.state, 'too_few_actions');
    assert.equal((await as('authenticated', owner, () => q1('SELECT public.claim_guarantee() AS r'))).r.claimed, false);

    // the operator asks for no minimum: eligible; three free months, once
    await as('authenticated', op, () => db.query("SELECT public.operator_set_guarantee('standard', 90, 0, 1)"));
    const before = (await q1('SELECT paid_until::text AS t FROM public.subscriptions WHERE seller_id = $1', [owner.seller_id])).t;   // microseconds kept
    const c = (await as('authenticated', owner, () => q1('SELECT public.claim_guarantee() AS r'))).r;
    assert.equal(c.claimed, true);
    assert.equal(c.months, 3);
    const after = (await q1(`SELECT paid_until = $2::timestamptz + interval '3 months' AS ok FROM public.subscriptions WHERE seller_id = $1`, [owner.seller_id, before])).ok;
    assert.equal(after, true);
    assert.equal((await as('authenticated', owner, () => q1('SELECT public.claim_guarantee() AS r'))).r.claimed, false, 'once');
    assert.equal((await as('authenticated', owner, () => q1('SELECT public.guarantee_status() AS g'))).g.state, 'claimed');
    assert.equal((await q1("SELECT count(*)::int n FROM public.audit_log WHERE seller_id = $1 AND action = 'billing.guarantee'", [owner.seller_id])).n, 1);
  });
});
