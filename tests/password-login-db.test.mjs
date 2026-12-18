// Run against a throwaway database with all migrations and test seed applied.
import test from 'node:test';
import assert from 'node:assert/strict';
import { createHash, randomUUID } from 'node:crypto';
import { client, asRole, asClaims, ownerOf, expectSqlError } from './helpers.mjs';
import { seedUuid } from '../scripts/seed.mjs';
const H=s=>createHash('sha256').update(s).digest('hex');
const V='scrypt$131072$8$1$'+'a'.repeat(32)+'$'+'b'.repeat(64);
const V2='scrypt$131072$8$1$'+'c'.repeat(32)+'$'+'d'.repeat(64);
const A=seedUuid('seller:negarin');
test('local password login: enrollment, device confirmation, aliases, reset, live revocation and privileged MFA',async()=>{
  const db=client(); await db.connect();
  const q=async(s,p=[])=> (await db.query(s,p)).rows[0]?.r;
  try {
    await asClaims(db,ownerOf(A),async()=>{
      const ordinary=await asRole(db,'none',async()=>{
        const id=await q("INSERT INTO public.local_users(phone,email) VALUES('+989121112233','pw-support@example.test') RETURNING id AS r");
        await db.query("INSERT INTO public.seller_members(user_id,seller_id,role,is_default) VALUES($1,$2,'support',true)",[id,A]);
        return id;
      });
      const admin=await asRole(db,'none',async()=>{
        const id=await q("INSERT INTO public.local_users(email) VALUES('pw-admin@example.test') RETURNING id AS r");
        await db.query('INSERT INTO public.platform_operators(user_id) VALUES($1)',[id]);
        return id;
      });
      await expectSqlError(db,'SELECT public.local_password_lookup($1,$2,null)',['pw-support@example.test',H('x')],'42501');
      await asRole(db,'app_public_actions',async()=>{
        const req=(ident,code)=>q('SELECT public.local_password_request($1,$2,$3,null) AS r',[H(ident),ident,H(code)]);
        const set=(ident,code,v=V)=>q('SELECT public.local_password_set($1,$2,$3,$4) AS r',[ident,H(code),v,H(randomUUID())]);
        const lookup=ident=>q('SELECT public.local_password_lookup($1,$2,null) AS r',[ident,H(ident)]);
        const start=(user,v,refresh,challenge,code,oldDevice=null,newDevice=null)=>q('SELECT public.local_password_start($1,$2,$3,$4,$5,$6,$7) AS r',[user,v,H(refresh),H(challenge),H(code),oldDevice && H(oldDevice),newDevice && H(newDevice)]);
        const confirm=(challenge,code,refresh)=>q('SELECT public.local_password_confirm($1,$2,$3) AS r',[H(challenge),H(code),H(refresh)]);
        const live=(user,family)=>q('SELECT public.local_password_session_live($1,$2) AS r',[user,family]);
        const phone='+989121112233',email='pw-support@example.test', adm='pw-admin@example.test';
        assert.equal(await req(email,'code'),'quiet'); // only primary is eligible for recovery
        assert.equal(await req(phone,'setup'),'send');
        assert.equal((await set(phone,'wrong')).ok,false);
        assert.equal((await set(phone,'setup')).ok,true);
        assert.equal((await set(phone,'setup')).ok,false);
        assert.equal((await lookup(phone)).user_id,ordinary);
        assert.equal((await lookup(email)).verifier,V);
        assert.equal((await start(ordinary,V2,'r0','c0','otp')).ok,false);
        assert.equal((await start(ordinary,V,'r1','c1','otp',null,'device')).mfa,true);
        assert.equal((await confirm('c1','bad','r2')).ok,false);
        const first=await confirm('c1','otp','r2');
        assert.equal(first.ok,true); assert.equal(first.remember,true);
        assert.equal(await live(ordinary,first.family),true);
        assert.equal((await confirm('c1','otp','r3')).ok,false);
        const known=await start(ordinary,V,'r4','c4','otp','device'); assert.equal(known.ok,true);
        assert.equal(await req(phone,'reset'),'send');
        assert.equal((await set(phone,'reset',V2)).ok,true);
        assert.equal(await live(ordinary,known.family),false);
        assert.equal((await start(ordinary,V,'r5','c5','otp','device')).ok,false);
        assert.equal((await start(ordinary,V2,'r6','c6','otp','device')).mfa,true);
        assert.equal(await req(adm,'setup'),'send'); assert.equal((await set(adm,'setup')).ok,true);
        assert.equal(await req(adm,'reset'),'quiet');
        const challenge=await start(admin,V,'r7','c7','otp',null,'admin-device'); assert.equal(challenge.mfa,true);
        const privileged=await confirm('c7','otp','r8'); assert.equal(privileged.ok,true); assert.notEqual(privileged.remember,true);
        assert.equal((await start(admin,V,'r9','c9','otp','admin-device')).mfa,true);
        await q('SELECT public.local_auth_logout($1) AS r',[H('r8')]);
        assert.equal(await live(admin,privileged.family),false);
      });
    });
  } finally {await db.end();}
});
