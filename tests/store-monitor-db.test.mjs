// Disposable PostgreSQL DB only. Exercises real read-only transactions; data is cleaned in finally.
import {test} from 'node:test';
import assert from 'node:assert/strict';
import {randomUUID,randomBytes} from 'node:crypto';
import {client,asClaims,expectSqlError} from './helpers.mjs';
test('manager/lead store scope, read-only enforcement, tampering, revocation, actual actor and visit history',async()=>{
 const db=client();await db.connect();
 const A=randomUUID(),B=randomUUID(),admin=randomUUID(),lead=randomUUID(),agent=randomUUID(),owner=randomUUID();
 const ids=[admin,lead,agent,owner],families=Object.fromEntries(ids.map(i=>[i,randomUUID()]));
 const claims=(u,s)=>({sub:u,role:'authenticated',session_family:families[u],...(s?{seller_id:s}:{kimia_team:true})});
 const q=async(sql,params=[]) => (await db.query(sql,params)).rows[0]?.r;
 const enter=(u,s,memberStore)=>asClaims(db,claims(u,memberStore),async()=>q("SELECT public.kimia_store_visit('enter',$1) r",[s]));
 // asClaims rolls back; a visit must instead commit to be usable by the separate READ ONLY request.
 const act=async(u,op,s=null,memberStore)=>{await db.query('BEGIN');try{
   await db.query('SET LOCAL ROLE authenticated');
   await db.query("SELECT set_config('request.jwt.claims',$1,true)",[JSON.stringify(claims(u,memberStore))]);
   const id=await q('SELECT public.kimia_store_visit($1,$2) r',[op,s]);
   await db.query('COMMIT');return id;
 }catch(e){await db.query('ROLLBACK');throw e}};
 const read=async(c,fn,ro=true)=>{await db.query(ro?'BEGIN READ ONLY':'BEGIN');try{
   await db.query('SET LOCAL ROLE authenticated');
   await db.query("SELECT set_config('request.jwt.claims',$1,true)",[JSON.stringify(c)]);
   return await fn();
 }finally{await db.query('ROLLBACK')}};
 try{
  await db.query("INSERT INTO public.sellers(id,name) VALUES($1,'Monitor test A'),($2,'Monitor test B')",[A,B]);
  for(const u of ids){
    await db.query("INSERT INTO public.local_users(id,email) VALUES($1,$2)",[u,u+'@example.invalid']);
    await db.query("INSERT INTO public.local_sessions(user_id,family,token_hash,expires_at,password_until) VALUES($1,$2,$3,now()+interval '1 hour',now()+interval '1 hour')",[u,families[u],randomBytes(32).toString('hex')]);
  }
  await db.query('INSERT INTO public.platform_operators(user_id) VALUES($1)',[admin]);
  await db.query('INSERT INTO app.support_leads(user_id,appointed_by) VALUES($1,$2)',[lead,admin]);
  await db.query("INSERT INTO public.seller_members(seller_id,user_id,role,status) VALUES($1,$2,'support','active'),($1,$3,'owner','active')",[A,agent,owner]);
  await assert.rejects(enter(owner,A,A),e=>e.code==='42501');
  await assert.rejects(enter(agent,B,A),e=>e.code==='42501');
  const av=await act(admin,'enter',A);
  const c={...claims(admin),seller_id:A,monitor_visit:av};
  const inside=async()=>q("SELECT app.current_seller_id()::text r");
  await read(c,async()=>{
    assert.equal(await inside(),A);
    assert.deepEqual((await db.query('SELECT id::text FROM public.sellers')).rows.map(r=>r.id),[A]);
    assert.equal(await q("SELECT app.current_user_id()::text r"),admin);
    assert.equal(await q("SELECT app.current_seller_role() r"),null);
    assert.equal(await q("SELECT app.sees_owner_views() r"),true);
    assert.ok(await q('SELECT public.sales_summary(current_date,30) r'));
    assert.ok(await q('SELECT public.data_quality_summary() r'));
    assert.ok(await q("SELECT public.goal_plan(current_date,jsonb_build_array(jsonb_build_object('horizon',3,'start',current_date,'end',current_date+89))) r"));
    for(const sql of ['SELECT * FROM public.customer_rfm_fast(current_date)','SELECT * FROM public.inventory_intelligence(current_date)','SELECT * FROM public.market_basket_active_rules(current_date)','SELECT * FROM public.competitor_alerts(current_date)']) await db.query(sql);
    assert.ok(await q('SELECT public.kimia_monitor_service() r'));
    assert.ok(await q('SELECT public.acc_profit_loss(current_date-30,current_date) r'));
    await db.query('SELECT * FROM public.acc_trial_balance(current_date)');
    await expectSqlError(db,"INSERT INTO public.products(seller_id,sku,name,cost_price,sale_price) VALUES($1,'x','x',1,2)",[A],'25006');
    await expectSqlError(db,"SELECT public.kimia_store_visit('enter',$1)",[B],'42501');
    await expectSqlError(db,"SELECT public.growth_read('full')",[],'42501');
    await expectSqlError(db,"SELECT * FROM app.kimia_store_visits",[],'42501');
  });
  assert.equal(await read(c,inside,false),null);
  assert.equal(await read({...c,seller_id:B},inside),null);
  assert.equal(await read({...c,sub:lead,session_family:families[lead]},inside),null);
  assert.equal(await read({...c,session_family:randomUUID()},inside),null);
  const lv=await act(lead,'enter',B);
  const lc={...claims(lead),seller_id:B,monitor_visit:lv};
  assert.equal(await read(lc,inside),B);
  const bv=await act(admin,'enter',B);
  assert.equal(await read(c,inside),null);
  const bc={...claims(admin),seller_id:B,monitor_visit:bv};
  assert.equal(await read(bc,inside),B);
  await act(admin,'return');
  assert.equal(await read(bc,inside),null);
  const sv=await act(agent,'enter',A,A);
  assert.equal(await read({...claims(agent,A),kimia_team:true,monitor_visit:sv},inside),null);
  await act(agent,'return',null,A);
  await db.query('DELETE FROM app.support_leads WHERE user_id=$1',[lead]);
  assert.equal(await read(lc,inside),null);
  await read(claims(admin),async()=>{
   const hist=await q('SELECT public.kimia_store_visit_history() r');
   assert.ok(hist.some(v=>v.actor===agent&&v.id===sv&&v.reason==='return'));
   assert.ok(hist.some(v=>v.id===av&&v.reason==='switch'));
   assert.ok(hist.some(v=>v.id===bv&&v.reason==='return'));
  });
  const a2=await act(admin,'enter',A);
  await db.query('UPDATE public.local_sessions SET revoked_at=now() WHERE user_id=$1',[admin]);
  assert.equal(await read({...c,monitor_visit:a2},inside),null);
 }finally{
  await db.query('DELETE FROM app.kimia_store_visits WHERE actor=ANY($1::uuid[])',[ids]).catch(()=>{});
  await db.query('DELETE FROM app.support_leads WHERE user_id=$1',[lead]).catch(()=>{});
  await db.query('DELETE FROM public.platform_operators WHERE user_id=$1',[admin]).catch(()=>{});
  await db.query('DELETE FROM public.seller_members WHERE seller_id=ANY($1::uuid[])',[[A,B]]).catch(()=>{});
  await db.query('DELETE FROM public.local_users WHERE id=ANY($1::uuid[])',[ids]).catch(()=>{});
  // Sellers may have append-only audit records; leave disposable test fixtures if deletion is disallowed.
  await db.query('DELETE FROM public.sellers WHERE id=ANY($1::uuid[])',[[A,B]]).catch(()=>{});
  await db.end();
 }
});
