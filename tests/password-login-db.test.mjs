// Password-only contract on a disposable migrated, seeded PostgreSQL DB.
import test from 'node:test';
import assert from 'node:assert/strict';
import { createHash, randomUUID } from 'node:crypto';
import { client, asRole, asClaims, ownerOf, expectSqlError } from './helpers.mjs';
import { seedUuid } from '../scripts/seed.mjs';
const H=s=>createHash('sha256').update(s).digest('hex');
const V='scrypt$131072$8$1$'+'a'.repeat(32)+'$'+'b'.repeat(64);
const V2='scrypt$131072$8$1$'+'c'.repeat(32)+'$'+'d'.repeat(64);
const A=seedUuid('seller:negarin');
test('password only: managed enrollment, first change, both aliases, privileged sign-in, reset and revocation, legacy OTP denied, signup isolation',async()=>{
 const db=client();await db.connect();
 const q=async(s,p=[])=>(await db.query(s,p)).rows[0]?.r;
 try{
 await asClaims(db,ownerOf(A),async()=>{
  const uid=await q("SELECT public.team_invite_password('staff-pwonly@example.test','staff',$1) AS r",[V]);
  await expectSqlError(db,'SELECT public.team_invite_password($1,$2,$3)',['staff-pwonly@example.test','staff',V2],'22023');
  const admin=await asRole(db,'none',async()=>{
   const u=await q("INSERT INTO public.local_users(email,phone) VALUES('admin-pwonly@example.test','+989121112233') RETURNING id AS r");
   await db.query('INSERT INTO public.platform_operators(user_id) VALUES($1)',[u]);
   await db.query('SELECT app.password_provision($1,$2)',[u,V]);return u;
  });
  const start=(u,v)=>q('SELECT public.local_password_start($1,$2,$3,NULL,NULL,NULL,NULL) AS r',[u,v,H(randomUUID())]);
  const change=(u,v,n)=>q('SELECT public.local_password_change($1,$2,$3) AS r',[u,v,n]);
  const live=(u,f)=>q('SELECT public.local_password_session_live($1,$2) AS r',[u,f]);
  await asRole(db,'app_public_actions',async()=>{
   await expectSqlError(db,'SELECT public.local_password_request($1,$2,$3,NULL)',[H('id'),'staff-pwonly@example.test',H('c')],'42501');
   await expectSqlError(db,'SELECT public.local_auth_verify_code($1,$2,$3)', ['staff-pwonly@example.test',H('c'),H('r')],'42501');
   await expectSqlError(db,'SELECT public.local_password_set($1,$2,$3,$4)',['staff-pwonly@example.test',H('c'),V2,H('r')],'42501');
   await expectSqlError(db,'SELECT public.local_password_confirm($1,$2,$3)',[H('challenge'),H('c'),H('r')],'42501');
   assert.equal((await start(uid,V)).change,true);
   assert.equal((await start(uid,V2)).ok,false);
   assert.equal(await change(uid,V2,V),false);
   assert.equal(await change(uid,V,V2),true);
   assert.equal((await start(uid,V)).ok,false);
   assert.equal((await start(uid,V2)).claims.seller_role,'staff');
   assert.equal((await q('SELECT public.local_password_lookup($1,$2,NULL) AS r',['+989121112233',H('phone')])).user_id,admin);
   assert.equal((await q('SELECT public.local_password_lookup($1,$2,NULL) AS r',['admin-pwonly@example.test',H('email')])).user_id,admin);
   assert.equal((await start(admin,V)).change,true);
   assert.equal(await change(admin,V,V2),true);
   const adm=await start(admin,V2);assert.equal(adm.ok,true);assert.equal(adm.claims.kimia_team,true);assert.equal(adm.mfa,undefined);
   const staff=await start(uid,V2);assert.equal(await live(uid,staff.family),true);
   assert.equal(await change(uid,V2,V),true);assert.equal(await live(uid,staff.family),false);
   const signup=(mail)=>asRole(db,'none',()=>q('SELECT public.local_password_signup(NULL,$1,$2,$3,$4,$5,NULL) AS r',[mail,'فروشگاه آزمایشی','other',V,H(mail)]),'app_public_actions');
   assert.equal(await signup('self-pwonly@example.test'),'ok');
   assert.equal(await signup('self-pwonly@example.test'),'conflict');
   assert.equal(await signup('admin-pwonly@example.test'),'conflict');
  });
  await expectSqlError(db,"SELECT public.team_invite_password('self-pwonly@example.test','staff',NULL)",[],'22023');
  await expectSqlError(db,'SELECT public.reset_managed_password($1,$2)',[admin,V],'42501');
  await db.query('SELECT public.reset_managed_password($1,$2)',[uid,V2]);
  await asRole(db,'app_public_actions',async()=>assert.equal((await start(uid,V2)).change,true));
  const adminClaims=await asRole(db,'none',()=>q('SELECT app.local_claims($1) AS r',[admin]));
  await db.query("SELECT set_config('request.jwt.claims',$1,true)",[JSON.stringify(adminClaims)]);
  const lead=await q("SELECT public.kimia_team_change('create',$1) AS r",[{name:'سرپرست آزمایشی',email:'lead-pwonly@example.test',kind:'lead',password_verifier:V}]);
  const agent=await q("SELECT public.kimia_team_change('create',$1) AS r",[{name:'پشتیبان آزمایشی',email:'agent-pwonly@example.test',kind:'agent',supervisor:lead,password_verifier:V}]);
  await asRole(db,'app_public_actions',async()=>{
   for (const person of [lead,agent]){assert.equal((await start(person,V)).change,true);assert.equal(await change(person,V,V2),true);assert.equal((await start(person,V2)).ok,true);}
  });
  await db.query('SELECT public.reset_managed_password($1,$2)',[lead,V]);
  await asRole(db,'app_public_actions',async()=>assert.equal((await start(lead,V)).change,true));
 });
 }finally{await db.end();}
});
