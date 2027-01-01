import { test } from 'node:test';
import assert from 'node:assert/strict';
import { client, asClaims, asRole, ownerOf, expectSqlError } from './helpers.mjs';
import { seedUuid } from '../scripts/seed.mjs';
import { accessTokenFor, LOCAL_ISSUER } from '../src/lib/local-auth.mjs';
import { verifyAccessToken } from '../src/lib/session-tokens.mjs';
test('Kimia team: tenant-free sign in, separation, multiple assignments, immediate suspension and owner veto', async () => {
  const db = client();
  await db.connect();
  const a = seedUuid('seller:negarin'),
    b = seedUuid('seller:arian');
  try {
    await asClaims(db, ownerOf(a), async () => {
      const one = async (s, p) => (await db.query(s, p)).rows[0];
      const login = async (c) => one("select set_config('request.jwt.claims',$1,true)", [JSON.stringify(c)]);
      const hook = async (id) =>
        asRole(db, 'none', async () => (await one('select app.local_claims($1) c', [id])).c);
      const change = 'select public.kimia_team_change($1,$2) id';
      const doIt = async (op, p) => (await one(change, [op, p])).id;
      const board = async () => (await one('select public.kimia_team_board() b')).b;
      await expectSqlError(db, 'select public.kimia_team_board()', [], '42501');
      await expectSqlError(db, "select app.kimia_first_admin('09120111221')", [], '42501');
      const admin = await asRole(db, 'none', async () => {
        await db.query('delete from public.platform_operators');
        return (await one("select app.kimia_first_admin('09120111221',null,'admin-team@example.test') id")).id;
      });
      const verifier='scrypt$131072$8$1$'+'a'.repeat(32)+'$'+'b'.repeat(64);
      await asRole(db,'none',()=>db.query('INSERT INTO app.password_credentials(user_id,verifier) VALUES($1,$2)',[admin,verifier]));
      await asRole(db, 'app_public_actions', async () => {
        for (const [i, identifier] of ['+989120111221', 'admin-team@example.test'].entries()) {
          const digest = String(i + 1).repeat(64);
          const lookup=(await one('SELECT public.local_password_lookup($1,$2,NULL) AS r',[identifier,digest])).r;
          const session=(await one('SELECT public.local_password_start($1,$2,$3,NULL,NULL,NULL,NULL) AS r',[lookup.user_id,verifier,digest])).r;
          assert.equal(session.user_id, admin);
          assert.equal(session.claims.kimia_team, true);
        }
      });
      await expectSqlError(db, "select public.team_invite('09120111221','staff')", [], '42501');
      const c = await hook(admin);
      assert.equal(c.kimia_team, true);
      assert.equal(c.seller_id, undefined);
      await login(c);
      assert.equal((await board()).role, 'admin');
      await one('select public.support_manage(\'phone\',\'{"message":"02123456789"}\')');
      const lead = await doIt('create', { name: 'سرپرست', phone: '09120111222', kind: 'lead' });
      const lc = await hook(lead);
      await login(lc);
      assert.equal((await one("select public.support_overview(true)->>'role' r")).r, 'lead');
      await expectSqlError(
        db,
        change,
        ['create', { name: 'سرپرست', phone: '09120111224', kind: 'lead' }],
        '42501',
      );
      const agent = await doIt('create', { name: 'پشتیبان', phone: '09120111223', kind: 'agent' });
      await expectSqlError(db,'select app.manage_capacity($1,1)',[agent],'42501');
      await login(c);
      await one('select app.manage_capacity($1,1)',[agent]);
      await login(lc);
      await doIt('assign', { person: agent, store: a });
      await expectSqlError(db,change,['assign',{person:agent,store:b}],'22023');
      assert.equal((await one('select used from app.capacity_list() where person=$1',[agent])).used,1);
      await login(c);
      await one('select app.manage_capacity($1,2)',[agent]);
      await login(lc);
      await doIt('assign', { person: agent, store: b });
      await login(c);
      await one('select app.manage_capacity($1,0)',[agent]);
      assert.equal((await one('select used from app.capacity_list() where person=$1',[agent])).used,2);
      await one('select app.manage_capacity($1,2)',[agent]);
      await login(lc);
      assert.equal((await board()).people.find((p) => p.id === agent).stores.length, 2);
      assert.equal((await hook(agent)).seller_role, 'support');
      await login(await hook(agent));
      const key=seedUuid('capacity-test');
      for(let i=0;i<2;i++)await one('select app.coach_sample($1,7,120,true)',[key]);
      await login(c);
      const timing=await one('select samples from app.capacity_list() where person=$1',[agent]);
      assert.equal(timing.samples[0].seconds,120);
      await login(ownerOf(a));
      await one("select public.support_permissions($1,ARRAY['customers'],false)", [agent]);
      await login(ownerOf(b));
      await asRole(db, 'none', () =>
        db.query("update public.seller_members set status='revoked' where seller_id=$1 and user_id=$2", [
          b,
          agent,
        ]),
      );
      await login(lc);
      await doIt('pause', { person: agent });
      assert.equal((await hook(agent)).seller_id, undefined);
      assert.equal((await hook(agent)).kimia_team, undefined);
      await doIt('resume', { person: agent });
      await expectSqlError(db, change, ['assign', { person: agent, store: b }], '42501');
      await asRole(db, 'none', async () => {
        assert.deepEqual(
          await one(
            'select support_blocks,support_data,status from public.seller_members where seller_id=$1 and user_id=$2',
            [a, agent],
          ),
          { support_blocks: ['customers'], support_data: false, status: 'active' },
        );
        await expectSqlError(
          db,
          "update public.local_users set email='someone@example.org' where id=$1",
          [lead],
          '42501',
        );
      });
      await doIt('detach', { person: agent, store: a });
      await doIt('assign', { person: agent, store: a });
      await login(c);
      await doIt('pause', { person: lead });
      await login(lc);
      await expectSqlError(db, 'select public.kimia_team_board()', [], '42501');
      await expectSqlError(db, 'select public.support_overview(true)', [], '42501');
      await login(c);
      await doIt('resume', { person: lead });
      await login(lc);
      await one('select public.kimia_team_login()');
      assert.equal((await board()).role, 'lead');
    });
  } finally {
    await db.end();
  }
});
test('identity-only token cannot carry a store role', () => {
  const secret = 'z'.repeat(48),
    user = seedUuid('team:agent');
  const token = accessTokenFor(user, { kimia_team: true }, { JWT_SECRET: secret });
  const c = verifyAccessToken(token, { jwtSecret: secret, issuer: LOCAL_ISSUER });
  assert.equal(c.kimia_team, true);
  assert.equal(c.seller_role, undefined);
  assert.equal(c.seller_id, '');
});
test('Supabase SMS sign in requests an existing account only, with the sms verification type', async (t) => {
  const { sendCode, verifyCode } = await import('../src/lib/gotrue.mjs');
  const calls = [];
  t.mock.method(globalThis, 'fetch', async (url, options) => {
    calls.push([url, JSON.parse(options.body)]);
    return Response.json({ access_token: 'test', refresh_token: 'test' });
  });
  const cfg = { url: 'https://example.test', anonKey: 'test' },
    phone = '+989120111221';
  await sendCode(cfg, phone);
  await verifyCode(cfg, phone, '123456');
  assert.deepEqual(calls, [
    ['https://example.test/auth/v1/otp', { phone, create_user: false }],
    ['https://example.test/auth/v1/verify', { phone, token: '123456', type: 'sms' }],
  ]);
});

test('Supervisors manage only their own agents. Admin can create, move and directly manage agents without changing store permissions', async () => {
  const db = client();
  await db.connect();
  const store = seedUuid('seller:negarin'),
    owner = ownerOf(store);
  try {
    await asClaims(db, owner, async () => {
      const one = async (s, p) => (await db.query(s, p)).rows[0];
      const login = async (sub) =>
        one("select set_config('request.jwt.claims',$1,true)", [
          JSON.stringify(sub ? { sub, role: 'authenticated', kimia_team: true } : owner),
        ]);
      const sql = 'select public.kimia_team_change($1,$2) id';
      const change = async (op, p) => (await one(sql, [op, p])).id;
      const board = async () => (await one('select public.kimia_team_board() b')).b;
      const ids = async () => ((await board()).people ?? []).map((m) => m.id).sort();
      const admin = await asRole(db, 'none', async () => {
        await db.query('delete from public.platform_operators');
        return (await one("select app.kimia_first_admin('09120111500') id")).id;
      });
      let n = 0;
      const add = (kind = 'agent', supervisor) =>
        change('create', { kind, name: 'عضو ' + ++n, phone: '0912011150' + n, supervisor });
      await login(admin);
      const direct = await add(),
        a = await add('lead'),
        b = await add('lead'),
        byAdmin = await add('agent', b);
      assert.equal((await board()).people.find((p) => p.id === direct).supervisor, null);
      await login(a);
      const x = await add(),
        y = await add();
      assert.deepEqual(await ids(), [x, y].sort());
      await expectSqlError(
        db,
        sql,
        ['create', { kind: 'agent', supervisor: b, name: 'عضو', phone: '09120111599' }],
        '42501',
      );
      await change('assign', { person: x, store });
      await login();
      await one("select public.support_permissions($1,ARRAY['customers'],false)", [x]);
      await login(b);
      const z = await add();
      assert.deepEqual(await ids(), [byAdmin, z].sort());
      for (const op of ['pause', 'resume', 'assign', 'detach', 'transfer']) {
        for (const person of [x, direct]) await expectSqlError(db, sql, [op, { person, store }], '42501');
      }
      assert.equal((await one("select public.support_overview(true)->>'role' r")).r, 'lead');
      await login(admin);
      await change('transfer', { person: x, supervisor: b });
      await login(a);
      assert.deepEqual(await ids(), [y]);
      await expectSqlError(db, sql, ['pause', { person: x }], '42501');
      await login(b);
      assert.deepEqual(await ids(), [byAdmin, x, z].sort());
      assert.equal((await board()).people.find((p) => p.id === x).stores[0].id, store);
      await expectSqlError(db, sql, ['transfer', { person: x }], '42501');
      await login(admin);
      await change('pause', { person: b });
      await expectSqlError(db, sql, ['transfer', { person: direct, supervisor: b }], '22023');
      await change('transfer', { person: x });
      await change('resume', { person: b });
      await login(b);
      assert.deepEqual(await ids(), [byAdmin, z].sort());
      await asRole(db, 'none', async () =>
        assert.deepEqual(
          await one(
            'select support_blocks,support_data,status from public.seller_members where seller_id=$1 and user_id=$2',
            [store, x],
          ),
          { support_blocks: ['customers'], support_data: false, status: 'active' },
        ),
      );
    });
  } finally {
    await db.end();
  }
});

test('only manager can remove team members; preserves stores, revokes access and retains history', async () => {
  const db = client();
  await db.connect();
  const shop = seedUuid('seller:negarin');
  try {
    await asClaims(db,ownerOf(shop),async()=>{
      const one=async(s,p)=>(await db.query(s,p)).rows[0];
      const root=(fn)=>asRole(db,'none',fn);
      const admin=await root(async()=>{
        await db.query('DELETE FROM public.platform_operators');
        return (await one("SELECT app.kimia_first_admin('09120111571') id")).id;
      });
      const login=async id=>{
        const {c}=await root(()=>one('SELECT app.local_claims($1) c',[id]));
        await db.query("SELECT set_config('request.jwt.claims',$1,true)",[JSON.stringify(c)]);
      };
      const sql='SELECT public.kimia_team_change($1,$2) id';
      const change=async(op,p)=>(await one(sql,[op,p])).id;
      const board=async()=>(await one('SELECT public.kimia_team_board() b')).b;
      await login(admin);
      const lead=await change('create',{name:'سرپرست',kind:'lead',phone:'09120111572'});
      const verifier='scrypt$131072$8$1$'+'a'.repeat(32)+'$'+'b'.repeat(64);
      const agent=await change('create',{name:'عضو',kind:'agent',supervisor:lead,phone:'09120111573',password_verifier:verifier});
      const suspended=await change('create',{name:'عضو دوم',kind:'agent',supervisor:lead,phone:'09120111574'});
      await change('pause',{person:suspended});
      await change('assign',{person:agent,store:shop});
      assert.ok((await db.query('SELECT public.growth_team() ids')).rows[0].ids.includes(agent));
      await root(async()=>{
        await db.query("INSERT INTO app.growth_requests(seller,author,coach,question) VALUES($1,$2,$3,'آزمون')",[shop,ownerOf(shop).sub,agent]);
        await db.query("INSERT INTO public.local_sessions(user_id,family,token_hash,expires_at) VALUES($1,gen_random_uuid(),repeat('1',64),now()+interval '1 hour')",[agent]);
      });
      await login(lead);
      await expectSqlError(db,sql,['delete',{person:agent,confirm:agent}],'42501');
      await login(admin);
      await expectSqlError(db,sql,['delete',{person:lead}],'42501');
      await expectSqlError(db,sql,['delete',{person:admin,confirm:admin}],'42501');
      await change('delete',{person:lead,confirm:lead});
      const state=await board();
      assert.ok(!state.leads?.some(x=>x.id===lead));
      const active=state.people.find(x=>x.id===agent);
      assert.equal(active.supervisor,null);
      assert.equal(active.stores[0].active,true);
      assert.equal(state.people.find(x=>x.id===suspended).enabled,false);
      await change('delete',{person:suspended,confirm:suspended});
      await change('delete',{person:agent,confirm:agent});
      await expectSqlError(db,sql,['resume',{person:agent}],'42501');
      await expectSqlError(db,sql,['delete',{person:agent,confirm:agent}],'42501');
      const final=await board();
      assert.ok(!final.people?.some(x=>[lead,agent,suspended].includes(x.id)));
      assert.ok(final.events.some(e=>e.action==='team.delete'));
      const r=await root(()=>one(`SELECT
        NOT app.password_active($1) AND NOT EXISTS(SELECT FROM app.password_credentials WHERE user_id=$1)
        AND NOT EXISTS(SELECT FROM public.local_sessions WHERE user_id=$1 AND revoked_at IS NULL)
        AND NOT EXISTS(SELECT FROM app.growth_coaches WHERE person=$1)
        AND EXISTS(SELECT FROM app.growth_requests WHERE coach=$1 AND revoked)
        AND NOT EXISTS(SELECT FROM public.seller_members WHERE user_id=$1 AND status='active')
        AND NOT EXISTS(SELECT FROM app.kimia_assignments WHERE person=$1 AND assigned)
        AND NOT EXISTS(SELECT FROM app.support_leads WHERE user_id=$2)
        AND EXISTS(SELECT FROM public.sellers WHERE id=$3 AND status='active') AS ok`,[agent,lead,shop]));
      assert.equal(r.ok,true);
    });
  } finally {await db.end();}
});

test('operator hands off active and suspended agents immediately or later without moving unrelated staff or stores', async()=>{
  const db=client();
  await db.connect();
  const shop=seedUuid('seller:negarin');
  try {
    await asClaims(db,ownerOf(shop),async()=>{
      const one=async(s,p)=>(await db.query(s,p)).rows[0];
      const root=fn=>asRole(db,'none',fn);
      const admin=await root(async()=>{
        await db.query('delete from public.platform_operators');
        return (await one("select app.kimia_first_admin('09120003200') id")).id;
      });
      const login=async who=>{
        const {c}=await root(()=>one('select app.local_claims($1) c',[who]));
        await db.query("select set_config('request.jwt.claims',$1,true)",[JSON.stringify(c)]);
      };
      const sql='select public.kimia_team_change($1,$2) id';
      const change=async(op,p)=>(await one(sql,[op,p])).id;
      const board=async()=>(await one('select public.kimia_team_board() b')).b;
      await login(admin);
      let i=0;
      const make=(kind,supervisor)=>change('create',{kind,supervisor,name:'عضو '+(++i),email:'report'+i+'@example.test'});
      const lead=()=>make('lead'), agent=s=>make('agent',s);
      const replacement=await lead(), other=await lead(), direct=await agent();
      for (const op of ['pause','delete']) {
        for (const later of [true,false]) {
          const person=await lead(), x=await agent(person), y=await agent(person), z=await agent(person);
          await change('pause',{person:y});
          if(later && op==='delete') await change('assign',{person:x,store:shop});
          const args={person,confirm:person,supervisor:replacement,reports:[x,y,z]};
          await expectSqlError(db,sql,[op,{...args,supervisor:person}],'22023');
          await expectSqlError(db,sql,[op,{...args,reports:[direct,y,z]}],'22023');
          assert.ok((await board()).leads.find(l=>l.id===person).enabled);
          if(later){
            await change(op,{person,confirm:person});
            const group=(await board()).pending.find(g=>g.id===person);
            assert.equal(group.removed,op==='delete');
            assert.deepEqual(group.members.sort(),[x,y,z].sort());
            await login(other);
            assert.equal((await board()).pending,null);
            await expectSqlError(db,sql,['handoff',args],'42501');
            await login(admin);
            await change('transfer',{person:z,supervisor:other});
            await expectSqlError(db,sql,['handoff',args],'22023');
            await change('pause',{person:replacement});
            await expectSqlError(db,sql,['handoff',{...args,reports:[x,y]}],'22023');
            await change('resume',{person:replacement});
            await change('handoff',{...args,reports:[y,x]});
          }else await change(op,args);
          await expectSqlError(db,sql,['handoff',args],'22023');
          if (op==='pause') await change('resume',{person});
          const b=await board(), member=id=>b.people.find(m=>m.id===id);
          assert.equal(member(x).supervisor,replacement);
          assert.equal(member(y).supervisor,replacement);
          assert.equal(member(y).enabled,false);
          assert.equal(member(z).supervisor,later?other:replacement);
          assert.equal(member(direct).supervisor,null);
          assert.ok(!b.pending?.some(g=>g.id===person));
          if(later && op==='delete')assert.ok(member(x).stores.some(s=>s.id===shop&&s.active));
        }
      }
    });
  }finally{ await db.end(); }
});
