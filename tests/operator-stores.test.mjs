// Migration 0198: the operator makes stores from /admin — the owner's login (reused when it exists), a trial or a
// store the operator runs (no subscription), one supporter per store, idempotent by the form's key, audited; the
// list with state and activity; the trial extended. Nobody but the operator. Rolled back.
import { after, before, test } from 'node:test';
import assert from 'node:assert/strict';
import { randomUUID } from 'node:crypto';
import { seedUuid } from '../scripts/seed.mjs';
import { asClaims, client, expectSqlError, ownerOf, tenant } from './helpers.mjs';

const A = seedUuid('seller:negarin');
let db;
before(async () => { db = client(); await db.connect(); });
after(() => db.end());
const q1 = async (sql, params) => (await db.query(sql, params)).rows[0];
const asSuper = async (fn) => { await db.query('RESET ROLE'); try { return await fn(); } finally { await db.query('SET LOCAL ROLE authenticated'); } };
const operator = () => asSuper(() => db.query('INSERT INTO public.platform_operators (user_id) VALUES ($1) ON CONFLICT DO NOTHING', [ownerOf(A).sub]));
const create = async (p) => (await q1('SELECT public.operator_create_store($1::jsonb) AS r', [JSON.stringify({ idempotency_key: randomUUID(), ...p })])).r;

test('a store with a trial: the owner by mobile, the supporter, the industry kept for the first login; once per key; audited', async () => {
  await asClaims(db, ownerOf(A), async () => {
    await operator();
    const key = randomUUID();
    const r = await create({ idempotency_key: key, name: '  فروشگاه   آزمون  ', industry: 'grocery', city: 'شیراز', owner_phone: '۰۹۱۲۰۰۰۱۹۸۱', billing: 'trial', trial_days: 21, support_phone: '09120001982' });
    assert.equal(r.created, true);
    assert.equal(r.owner_login, '+989120001981');
    assert.deepEqual(await create({ idempotency_key: key, name: 'دوباره', owner_phone: '09120001981' }), { seller_id: r.seller_id, created: false }, 'the same form twice: one store');
    const s = await asSuper(() => q1(`SELECT s.name, s.industry, s.city, (sub.trial_ends_at - now()) > interval '20 days 23 hours' AS trial21, sub.paid_until
      FROM public.sellers s JOIN public.subscriptions sub ON sub.seller_id = s.id WHERE s.id = $1`, [r.seller_id]));
    assert.deepEqual([s.name, s.industry, s.city, s.trial21, s.paid_until], ['فروشگاه آزمون', 'grocery', 'شیراز', true, null]);
    const members = (await asSuper(() => db.query(`SELECT m.role, u.phone FROM public.seller_members m JOIN public.local_users u ON u.id = m.user_id
      WHERE m.seller_id = $1 AND m.status = 'active' ORDER BY m.role`, [r.seller_id]))).rows;
    assert.deepEqual(members.map((m) => [m.role, m.phone]), [['owner', '+989120001981'], ['support', '+989120001982']]);
    assert.ok(await asSuper(() => q1("SELECT 1 AS x FROM public.audit_log WHERE seller_id = $1 AND action = 'store.created_by_operator'", [r.seller_id])));
    assert.ok(await asSuper(() => q1("SELECT 1 AS x FROM public.operator_audit WHERE action = 'store.create' AND detail ->> 'seller_id' = $1", [r.seller_id])));
    // the list: found by name and by the owner's mobile, with its state and people
    const byName = (await q1('SELECT public.operator_stores($1) AS l', ['آزمون'])).l.find((x) => x.id === r.seller_id);
    assert.deepEqual([byName.state, byName.made_by_operator, byName.owners[0].phone, byName.support.phone, Number(byName.invoices_30d)], ['trial', 'trial', '+989120001981', '+989120001982', 0]);
    assert.ok((await q1('SELECT public.operator_stores($1) AS l', ['09120001981'])).l.some((x) => x.id === r.seller_id));
    // one supporter: a new one replaces the old; none removes it
    await db.query('SELECT public.operator_set_support($1, $2)', [r.seller_id, '09120001983']);
    const sup = async () => (await asSuper(() => db.query(`SELECT u.phone FROM public.seller_members m JOIN public.local_users u ON u.id = m.user_id
      WHERE m.seller_id = $1 AND m.role = 'support' AND m.status = 'active'`, [r.seller_id]))).rows.map((x) => x.phone);
    assert.deepEqual(await sup(), ['+989120001983']);
    await db.query('SELECT public.operator_set_support($1, NULL)', [r.seller_id]);
    assert.deepEqual(await sup(), []);
    await expectSqlError(db, 'SELECT public.operator_set_support($1, $2)', [r.seller_id, '09120001981'], '22023');   // the owner is not its supporter
    // the trial: days more
    const until = (await q1('SELECT public.operator_extend_trial($1, 10) AS u', [r.seller_id])).u;
    assert.ok(new Date(until) - Date.now() > 30 * 86_400_000);
    await expectSqlError(db, 'SELECT public.operator_extend_trial($1, 91)', [r.seller_id], '22023');
  });
});

test('a store the operator runs: no subscription; an existing login is reused; bad input refused', async () => {
  await asClaims(db, ownerOf(A), async () => {
    await operator();
    const ownerA = await asSuper(() => q1('SELECT u.phone, u.email FROM public.local_users u WHERE u.id = $1', [ownerOf(A).sub]));
    const r = await create({ name: 'شعبه دوم', owner_email: ownerA?.email ?? 'second@test.ir', billing: 'managed' });
    assert.equal(await asSuper(() => q1('SELECT count(*)::int n FROM public.subscriptions WHERE seller_id = $1', [r.seller_id])).then((x) => x.n), 0);
    assert.equal((await q1('SELECT public.operator_stores($1) AS l', ['شعبه دوم'])).l.find((x) => x.id === r.seller_id).state, 'unmanaged');
    if (ownerA?.email) {
      assert.equal(await asSuper(() => q1("SELECT user_id FROM public.seller_members WHERE seller_id = $1 AND role = 'owner'", [r.seller_id])).then((x) => x.user_id), ownerOf(A).sub, 'the same login, a second store');
    }
    await expectSqlError(db, 'SELECT public.operator_extend_trial($1, 5)', [r.seller_id], '22023');   // no trial to extend
    for (const bad of [{ name: 'x', owner_phone: '09120001985' }, { name: 'فروشگاه', owner_phone: '12345' }, { name: 'فروشگاه' },
      { name: 'فروشگاه', owner_phone: '09120001985', billing: 'free' }, { name: 'فروشگاه', owner_phone: '09120001985', trial_days: 200 },
      { name: 'فروشگاه', owner_phone: '09120001985', support_phone: '09120001985' }]) {
      await expectSqlError(db, 'SELECT public.operator_create_store($1::jsonb)', [JSON.stringify({ idempotency_key: randomUUID(), ...bad })], '22023');
    }
  });
});

test('nobody but the operator', async () => {
  for (const claims of [ownerOf(A), tenant(A)]) {
    await asClaims(db, claims, async () => {
      await expectSqlError(db, 'SELECT public.operator_create_store($1::jsonb)', [JSON.stringify({ idempotency_key: randomUUID(), name: 'فروشگاه', owner_phone: '09120001986' })], '42501');
      await expectSqlError(db, 'SELECT public.operator_stores(NULL)', [], '42501');
      await expectSqlError(db, 'SELECT public.operator_set_support($1, NULL)', [A], '42501');
      await expectSqlError(db, 'SELECT public.operator_extend_trial($1, 5)', [A], '42501');
      await expectSqlError(db, 'SELECT * FROM public.operator_store_creations', [], '42501');
    });
  }
});

test('external terms: operator as owner, calendar extension, stale form and duplicate protection', async () => {
  await asClaims(db,ownerOf(A),async()=>{
    await operator();
    const id=ownerOf(A).sub;
    await asSuper(()=>db.query("INSERT INTO public.local_users(id,email) VALUES ($1,'operator-term@example.test') ON CONFLICT(id) DO NOTHING",[id]));
    const input={name:'فروشگاه مدیر',billing:'managed',term_months:3,self_owner:true,idempotency_key:randomUUID()};
    await expectSqlError(db,'SELECT public.operator_create_store($1)',[input],'22023');
    input.support_phone='09120001982';
    const {seller_id:sid}=await create(input);
    assert.deepEqual(await asSuper(()=>q1('select messaging_enabled from messaging_settings where seller_id=$1',[sid])),{messaging_enabled:false});
    assert.equal((await create(input)).created,false);
    const read=async()=> (await q1("SELECT public.operator_stores($1)->0 AS s",[input.name])).s;
    const store=await read();
    assert.equal(store.term_months,3);
    assert.equal(store.own_store,true);
    await expectSqlError(db,'SELECT public.operator_select_owned($1)',[seedUuid('seller:arian')],'42501');
    await db.query('SELECT public.operator_select_owned($1)',[sid]);
    assert.equal((await asSuper(()=>q1("SELECT app.local_claims($1)->>'seller_id' AS selected",[id]))).selected,sid);
    assert.equal(store.state,'active');
    assert.equal((await asSuper(()=>q1("SELECT user_id FROM public.seller_members WHERE seller_id=$1 AND role='owner'",[sid]))).user_id,id);
    const apply='SELECT public.operator_apply_term($1,$2,$3)';
    await expectSqlError(db,apply,[sid,4,store.ends_at],'22023');
    await db.query("SELECT set_config('app.term_fee','2400000',true)");
    await db.query(apply,[sid,6,store.ends_at]);
    assert.equal((await asSuper(()=>q1("select fee::int amount from public.store_term_costs where seller_id=$1",[sid]))).amount,2400000);
    await expectSqlError(db,apply,[sid,6,store.ends_at],'22023');
    const renewed=await read();
    assert.equal(renewed.term_months,6);
    // Renewal months follow the store calendar. UTC can still be on the 30th when Tehran is on the 31st.
    await db.query("SET LOCAL TIME ZONE 'Asia/Tehran'");
    assert.equal((await q1("SELECT $1::timestamptz + interval '6 months' = $2::timestamptz AS ok",[store.ends_at,renewed.ends_at])).ok,true);
    await db.query(apply,[sid,12,renewed.ends_at]);
    assert.equal((await read()).term_months,12);
    await expectSqlError(db,'SELECT public.operator_create_store($1)',[{...input,idempotency_key:randomUUID()}],'22023');
    await expectSqlError(db,'SELECT public.operator_create_store($1)',[{...input,idempotency_key:randomUUID(),owner_email:'someone@example.org'}],'22023');
  });
});
test('a shop owner alone cannot grant a subscription', async()=>{
  await asClaims(db,ownerOf(A),async()=>expectSqlError(db,'SELECT public.operator_apply_term($1,3,NULL)',[A],'42501'));
});

test('checkout, coupon configuration and support activation are unavailable to application roles',async()=>{
  for (const [role,functions] of [
    ['authenticated',['public.operator_save_coupon(text,numeric,integer,timestamptz,integer[],boolean,text)',
    'public.billing_quote(text,integer,text)','public.billing_start(text,integer,text,text,text)',
    'public.support_activate_subscription(uuid)','public.operator_set_plan(text,text,bigint,boolean)',
    'public.success_fees_settle(date)']],
    ['app_public_actions',['public.billing_confirm(text,text,boolean)']],
    ['app_worker',['public.success_fees_settle(date)']]
  ]) for (const fn of functions) assert.equal((await q1("SELECT has_function_privilege($1,$2,'EXECUTE') AS ok",[role,fn])).ok,false,fn);
});

test('standalone manager can own a new store with an assigned team agent, never join an unrelated store',async()=>{
  const uid=randomUUID();
  await asClaims(db,{sub:uid,role:'authenticated',kimia_team:true},async()=>{
    await asSuper(async()=>{
      await db.query("INSERT INTO public.local_users(id,email) VALUES ($1,'operator-new@example.test')",[uid]);
      await db.query("INSERT INTO public.platform_operators(user_id) VALUES ($1)",[uid]);
      await expectSqlError(db,"INSERT INTO public.seller_members(seller_id,user_id,role) VALUES($1,$2,'owner')",[A,uid],'42501');
    });
    const phone='09129998192';
    const {agent}=await q1("SELECT public.kimia_team_change('create',$1) AS agent",[{name:'پشتیبان تست',kind:'agent',phone}]);
    const {seller_id:sid}=await create({name:'مالکیت مستقیم',billing:'managed',term_months:12,self_owner:true,support_phone:phone});
    const result=await asSuper(()=>q1("SELECT app.local_claims($1) AS manager,app.local_claims($2) AS agent",[uid,agent]));
    assert.equal(result.manager.seller_role,'owner');
    assert.equal(result.agent.seller_id,sid);
    assert.equal(result.agent.seller_role,'support');
    await db.query("SELECT set_config('request.jwt.claims',$1,true)",[JSON.stringify(result.manager)]);
    assert.equal((await q1('SELECT contract FROM public.service_review_period()')).contract,true);
    assert.equal((await q1('SELECT public.am_operator() AS ok')).ok,true);
  });
});
