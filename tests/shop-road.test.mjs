import { test } from 'node:test';
import assert from 'node:assert/strict';
import { randomUUID } from 'node:crypto';
import { seedUuid } from '../scripts/seed.mjs';
import { asRole, asClaims, client, ownerOf, tenant, expectSqlError } from './helpers.mjs';
import { road, currentWork, planRoad } from '../src/modules/support/road.ts';
const day = '2026-10-01',
  base = {
    trade: 'grocery',
    orders: 0,
    requests: 0,
    staff: 1,
    days: 0,
    lost: 0,
    price: 0,
    age: 0,
    todo: 0,
    afterStock: 0,
  };
test('no history or owner activity needed, bottlenecks change the route', () => {
  const pick = (delta = {}, last, n = 0) => planRoad({ ...base, ...delta }, last, n, day);
  assert.equal(pick().rank, 2);
  assert.equal(pick().next, 'basket');
  assert.equal(pick({ trade: 'gold' }).next, 'budget');
  assert.equal(pick({ staff: 0 }).next, 'setup');
  assert.equal(pick({ age: 4 }).rank, 0);
  assert.equal(pick({ orders: 4, price: 3 }).next, 'offer');
  const active = { task: 'stock', age: 0, target: 'counter', result: null };
  assert.equal(pick({}, active).stage, 3);
  assert.equal(pick({ afterStock: 1 }, active).stage, 4);
  assert.equal(pick({ afterStock: 1 }, { ...active, result: 'done' }).stage, 4);
  assert.equal(pick({afterStock:1,orders:5,days:3},{...active,result:'done'}).stage,6);
  assert.equal(pick({}, { ...active, result: 'done' }).stage, 4);
  assert.equal(pick({}, { ...active, result: 'blocked' }, 2).rank, 0);
});
test('support assigns one store-scoped work item, cashier resolves it once, owner can read, blocks apply', async () => {
  const db = client(),
    a = seedUuid('seller:negarin'),
    b = seedUuid('seller:arian');
  await db.connect();
  try {
    await asClaims(db, ownerOf(a), async () => {
      const sub = randomUUID(),
        agent = { sub, seller_id: a, role: 'authenticated' };
      const root = (s, v) => asRole(db, 'none', () => db.query(s, v));
      const login = (c) => db.query("select set_config('request.jwt.claims',$1,true)", [JSON.stringify(c)]);
      const d = (await db.query('select (now() at time zone app.business_tz())::date::text d')).rows[0].d;
      await root(
        "insert into public.seller_members(user_id,seller_id,role,support_data) values($1,$2,'support',true)",
        [sub, a],
      );
      await login(agent);
      assert.equal((await road(db, d)).edit, true);
      const add = "insert into public.shop_work(task,target) values('stock','counter') returning id";
      const id = (await db.query(add)).rows[0].id;
      await expectSqlError(db, add, [], '23505');
      await login(ownerOf(b));
      assert.equal(await currentWork(db, d), undefined);
      await login(tenant(a));
      assert.equal((await currentWork(db, d)).id, id);
      await expectSqlError(db, add, [], '42501');
      await db.query('select public.record_inquiry($1::jsonb)', [
        {
          product_text: 'کالای آزمایشی',
          asked: 'availability',
          channel: 'in_store',
          outcome: 'out_of_stock',
        },
      ]);
      await login(agent);
      const later = (await db.query("select ($1::date+45)::text d",[d])).rows[0].d;
      const delayed = await road(db,later);
      assert.equal(delayed.f.afterStock,1);
      assert.equal(delayed.f.requests,0);
      await login(tenant(a));
      assert.equal(
        (await db.query("update public.shop_work set result='done' where id=$1", [id])).rowCount,
        1,
      );
      assert.equal(
        (await db.query("update public.shop_work set result='blocked' where id=$1", [id])).rowCount,
        0,
      );
      await login(ownerOf(a));
      assert.equal((await road(db, d)).evidence, 1);
      await login(agent);
      assert.equal((await road(db, d)).last.result, 'done');
      await root('update public.seller_members set support_data=false where user_id=$1', [sub]);
      assert.equal((await road(db, d)).edit, false);
      await expectSqlError(db, add, [], '42501');
      await root("update public.seller_members set support_blocks=array['customers'] where user_id=$1", [
        sub,
      ]);
      assert.equal(await road(db, d), null);
      assert.equal(await currentWork(db, d), undefined);
    });
  } finally {
    await db.end();
  }
});

test('a brand new store has a route before owner login, and cashier cannot close a guide-only task', async () => {
  const db = client(),
    store = randomUUID(),
    agent = randomUUID(),
    staff = randomUUID();
  await db.connect();
  try {
    await asClaims(db, { sub: agent, seller_id: store, role: 'authenticated' }, async () => {
      const root = (sql, p) => asRole(db, 'none', () => db.query(sql, p));
      const login = (sub) =>
        db.query("select set_config('request.jwt.claims',$1,true)", [
          JSON.stringify({ sub, seller_id: store, role: 'authenticated' }),
        ]);
      const today = (await db.query('select (now() at time zone app.business_tz())::date::text d')).rows[0].d;
      await root("insert into public.sellers(id,name,industry) values($1,'تازه','grocery')", [store]);
      await root(
        "insert into public.seller_members(seller_id,user_id,role,support_data) values($1,$2,'support',true)",
        [store, agent],
      );
      assert.equal((await road(db, today)).next, 'setup');
      await root("insert into public.seller_members(seller_id,user_id,role) values($1,$2,'staff')", [
        store,
        staff,
      ]);
      const r = await road(db, today);
      assert.deepEqual([r.next, r.stage, r.rank, r.f.orders, r.f.requests], ['basket', 0, 2, 0, 0]);
      await db.query("insert into public.shop_work(task,target) values('setup','support')");
      await login(staff);
      assert.equal(await currentWork(db, today), undefined);
      assert.equal((await db.query("update public.shop_work set result='done'")).rowCount, 0);
      await login(agent);
      assert.equal((await db.query("update public.shop_work set result='done'")).rowCount, 1);
      assert.equal((await road(db, today)).stage, 4);
      await root("update public.seller_members set status='revoked' where seller_id=$1 and user_id=$2", [
        store,
        agent,
      ]);
      assert.equal(await road(db, today), null);
    });
  } finally {
    await db.end();
  }
});
