// Integration: disposable database with all migrations and test seed. Always rolls back.
import {test} from 'node:test';
import assert from 'node:assert/strict';
import {randomUUID} from 'node:crypto';
import {client,asClaims,asRole,ownerOf,expectSqlError} from './helpers.mjs';
import {seedUuid} from '../scripts/seed.mjs';
const A=seedUuid('seller:negarin'), B=seedUuid('seller:arian');
test('portfolio respects live scope, owner veto, manager/lead rights, and follow-up ownership',async()=>{
 const db=client(); await db.connect();
 const agent=randomUUID(), other=randomUUID(), admin=randomUUID(), lead=randomUUID(), unassigned=randomUUID();
 const q=async(s,p=[]) => (await db.query(s,p)).rows[0]?.r;
 const claim=(sub,seller_id,extra={})=>({sub,seller_id,role:'authenticated',...extra});
 const set=async c=>db.query("SELECT set_config('request.jwt.claims',$1,true)",[JSON.stringify(c)]);
 const date=await q("SELECT (now() AT TIME ZONE 'Asia/Tehran')::date::text AS r");
 const read=()=>q('SELECT public.support_portfolio($1::date) r',[date]);
 try {await asClaims(db,ownerOf(A),async()=>{
  await expectSqlError(db,'SELECT public.support_portfolio($1::date)',[date],'42501');
  await asRole(db,'none',async()=>{
   await db.query("INSERT INTO public.sellers(id,name) VALUES($1,'بدون پشتیبان آزمون')",[unassigned]);
   await db.query("INSERT INTO public.seller_members(seller_id,user_id,role,status) VALUES($1,$2,'support','active'),($3,$4,'support','active')",[A,agent,B,other]);
   await db.query('INSERT INTO public.platform_operators(user_id) VALUES($1)',[admin]);
   await db.query('INSERT INTO app.support_leads(user_id,appointed_by) VALUES($1,$2)',[lead,admin]);
  });
  await set(claim(agent,A));
  const rows=await read(); assert.deepEqual(rows.map(s=>s.id),[A]);
  assert.equal(rows[0].goalVisible,true);
  await expectSqlError(db,'SELECT * FROM app.support_followups',[],'42501');
  const id=await q("SELECT public.support_followup_change('add',$1::date,'تماس آزمایشی',null) r",[date]);
  assert.equal((await read())[0].due,1);
  await set(claim(other,B));
  await expectSqlError(db,"SELECT public.support_followup_change('complete',null,'نتیجه آزمون',$1)",[id],'42501');
  await set(claim(agent,B));
  await expectSqlError(db,'SELECT public.support_portfolio($1::date)',[date],'42501');
  await expectSqlError(db,"SELECT public.support_followup_change('add',$1::date,'تماس آزمایشی',null)",[date],'42501');
  await set(claim(agent,A));
  await q("SELECT public.support_followup_change('complete',null,'نتیجه ثبت شد',$1) r",[id]);
  assert.equal((await read())[0].due,0);
  await asRole(db,'none',async()=>db.query("UPDATE public.seller_members SET support_blocks=ARRAY['goal','tasks','activation','marketing'] WHERE seller_id=$1 AND user_id=$2",[A,agent]));
  const blocked=(await read())[0];assert.equal(blocked.goalVisible,false);assert.equal(blocked.target,null);assert.equal(blocked.actual,null);assert.equal(blocked.recent,null);assert.equal(blocked.subscriptionDays,null);assert.equal(blocked.pending,null);assert.deepEqual(blocked.followups,[]);assert.equal(blocked.due,null);
  await expectSqlError(db,"SELECT public.support_followup_change('add',$1::date,'تماس آزمایشی',null)",[date],'42501');
  for(const id of [admin,lead]){
    await set(claim(id,undefined,{kimia_team:true}));
    const all=await read(); assert.ok(all.some(s=>s.id===A));assert.ok(all.some(s=>s.id===B));assert.equal(all.find(s=>s.id===unassigned).agents.length,0);assert.equal(new Set(all.map(s=>s.id)).size,all.length);
  }
  await asRole(db,'none',async()=>db.query('DELETE FROM app.support_leads WHERE user_id=$1',[lead]));
  await expectSqlError(db,'SELECT public.support_portfolio($1::date)',[date],'42501');
 });}finally{await db.end();}
});
