import test from 'node:test';
import assert from 'node:assert/strict';
import { targets, integer, coach, compare, allocation } from '../src/lib/acquisition-plan.ts';
import { installed, currentPlan, discovery, progress, archive } from '../src/modules/acquisition/plan.ts';
import { client, asClaims, asRole, ownerOf, tenant, expectSqlError } from './helpers.mjs';
import { seedUuid } from '../scripts/seed.mjs';
const spec = {
  ticket: 30000000,
  revenue: 300000000,
  profit: 0,
  unit: 5000000,
  risk: 500000,
  budget: 20000000,
  contact: 5,
  convert: 20,
  duration: 30,
};
test('gold: 300m from 10 buyers, 50 inquiries and 1000 contacts. Risk and profit can bind', () => {
  assert.deepEqual(targets(spec), {
    buyers: 10,
    leads: 50,
    reach: 1000,
    net: 25000000,
    margin: 4500000,
    cap: 2000000,
  });
  assert.equal(targets({ ...spec, profit: 30000000 }).buyers, 12);
  assert.equal(targets({ ...spec, risk: 5000000 }), null);
  assert.equal(targets({ ...spec, contact: 0 }), null);
  assert.equal(integer('۳۰۰٬۰۰۰'), 300000);
  assert.equal(integer('۰.۵'), null);
  assert.equal(integer('1,2'), null);
});
test('cash stays in reserve if realised return or attribution is weak', () => {
  const r = { channel: 'direct', spend: 100, cac: 10, new_customers: 10, ltv_cac: 3, payback: 1 };
  assert.equal(allocation([r], 100).reserve, 40);
  assert.equal(allocation([{ ...r, payback: 0.9 }], 100).reserve, 100);
  assert.equal(allocation([r, { ...r, channel: 'unknown' }], 100).reserve, 100);
});
test('no early winner and no paid scaling on missing costs', () => {
  const a = { people: 100, buyers: 50, answered: 98, gain: 800 },
    b = { ...a, buyers: 10, gain: 200 };
  assert.match(compare(a, b, true), /پاسخ الف/);
  assert.doesNotMatch(compare(a, b, false), /پاسخ الف/);
  assert.doesNotMatch(compare({ ...a, gain: null }, b, true), /پاسخ الف/);
  const facts = { buyers: 0, people: 0, gain: 0, sales: 0, waiting: 0 };
  assert.equal(coach(spec, facts, 30, null, null).daily, 0);
  assert.equal(coach(spec, facts, 30, 0, 20000000).daily, 0);
  assert.equal(coach(spec, facts, 30, 0, 0).today, 2);
});
test('tenant-scoped plans, first contact, first and repeat purchase, idempotent reply and close', async () => {
  const db = client();
  await db.connect();
  const a = seedUuid('seller:negarin'),
    b = seedUuid('seller:arian');
  const row = async (sql, v = []) => (await db.query(sql, v)).rows[0];
  const create = 'insert into public.acquisition_plans(ends,spec) values(current_date+5,$1) returning id';
  try {
    await asClaims(db, ownerOf(a), async () => {
      assert.equal(await installed(db), true);
      await discovery(db, '2026-10-01');
      const { id } = await row(create, [spec]);
      await expectSqlError(db, create, [spec], '23505');
      assert.equal((await currentPlan(db, '2026-10-01', true)).id, id);
      const c = (
        await row("insert into public.customers(code) values('AP-'||gen_random_uuid()) returning id")
      ).id;
      await asRole(db, 'none', async () => {
        await db.query("update public.acquisition_plans set started=now()-interval '2 hours' where id=$1", [
          id,
        ]);
        await db.query(
          "insert into public.inquiries(seller_id,customer_id,product_text,channel,created_at) select $1,$2,'test','phone',now()-interval '1 hour' from generate_series(1,2)",
          [a, c],
        );
      });
      const result = await progress(db, id);
      assert.equal(result.facts.people, 1);
      assert.equal(result.queue[0].id, c);
      for (let n = 0; n < 2; n++)
        await db.query(
          'insert into public.acquisition_replies(plan_id,customer_id) values($1,$2) on conflict do nothing',
          [id, c],
        );
      await asRole(db, 'none', () =>
        db.query(
          "insert into public.invoices(seller_id,customer_id,order_number,status,subtotal,total_amount,net_profit,purchased_at) select $1,$2,'trial-'||gen_random_uuid(),'completed',100,100,10,now()-n*interval '1 minute' from generate_series(1,2)n",
          [a, c],
        ),
      );
      const { facts: f } = await progress(db, id);
      assert.deepEqual(
        [f.people, f.buyers, f.second, f.converted, f.gain, f.a.answered + f.b.answered],
        [1, 1, 1, 1, null, 1],
      );
      await db.query(
        "update public.acquisition_plans set closed=now(),decision='stop',review='{}' where id=$1",
        [id],
      );
      assert.equal((await archive(db)).length, 1);
      for (const user of [ownerOf(b), tenant(a)]) {
        await db.query("select set_config('request.jwt.claims',$1,true)", [JSON.stringify(user)]);
        assert.equal((await archive(db)).length, 0);
      }
      await expectSqlError(db, create, [spec], '42501');
    });
  } finally {
    await db.end();
  }
});
test('recent inquiries do not depress mature conversion or encourage excess spend', () => {
  const f = {
    buyers: 0,
    people: 12,
    waiting: 0,
    pipeline: 0,
    anonymous: 0,
    stock: 0,
    price: 0,
    gain: 0,
    sales: 0,
    mature: 0,
    matureBuyers: 0,
  };
  assert.ok(coach(spec, f, 30, 200, 0).daily > 0);
  assert.equal(coach(spec, { ...f, mature: 10 }, 30, 200, 0).daily, 0);
  assert.equal(coach(spec, { ...f, costMissing: 1 }, 30, 200, 0).daily, 0);
  assert.equal(coach(spec, { ...f, pipeline: 50 }, 30, 200, 0).today, 0);
  assert.equal(coach(spec, f, 0, 200, 0).daily, 0);
});
test('storefront records a permitted first source, ignores later attribution and rejects unknown channel labels', async () => {
  const db = client();
  await db.connect();
  const a = seedUuid('seller:negarin');
  try {
    await asClaims(db, ownerOf(a), async () => {
      const row = async (sql, v = []) => (await db.query(sql, v)).rows[0];
      const code = (await row('select public.set_storefront(true,null) code')).code;
      const pub = async (sql, v) => {
        await db.query("SELECT set_config('request.jwt.claims','{}',true)");
        try {
          return await asRole(db, 'app_public_actions', () => row(sql, v));
        } finally {
          await db.query("SELECT set_config('request.jwt.claims',$1,true)", [JSON.stringify(ownerOf(a))]);
        }
      };
      const prod = (await pub('select public.storefront_page($1) p', [code])).p.products[0].id;
      for (const [phone, source, want] of [
        ['09120007788', 'instagram', 'instagram'],
        ['09120007788', 'telegram', 'instagram'],
        ['09120007789', 'unlisted', 'direct'],
      ]) {
        await db.query("select set_config('app.storefront_channel',$1,true)", [source]);
        const r = await pub("select public.storefront_request($1,$2,$3,'',false,null) s", [
          code,
          prod,
          phone,
        ]);
        assert.equal(r.s, 'sent');
        assert.equal(
          (
            await row(
              'select acquisition_channel from public.customers where phone_norm=app.normalize_phone($1)',
              [phone],
            )
          ).acquisition_channel,
          want,
        );
      }
    });
  } finally {
    await db.end();
  }
});
