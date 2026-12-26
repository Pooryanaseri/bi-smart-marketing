import test from 'node:test';
import assert from 'node:assert/strict';
import { validate, estimate } from '../src/modules/hub/rank.ts';
import { winner, experiments } from '../src/modules/hub/experiment.ts';
import { partnership } from '../src/modules/hub/partners.ts';
import { client, asClaims, asRole, ownerOf } from './helpers.mjs';
import { seedUuid } from '../scripts/seed.mjs';
import { coach, targets } from '../src/lib/acquisition-plan.ts';
test('Local launch adjusts reach and protects an exhausted budget', () => {
  for (const count of [10, 50, 100]) {
    const spec = {
      revenue: count * 100,
      profit: 0,
      ticket: 100,
      unit: 40,
      risk: 10,
      budget: 50,
      duration: 30,
      contact: 5,
      convert: 20,
    };
    assert.equal(targets(spec).buyers, count);
    const facts = { buyers: 0, gain: 0, sales: 0, waiting: 0, price: 0, stock: 0, people: 0 };
    assert.equal(coach(spec, facts, 1, 0, 50).daily, 0);
    assert.equal(coach(spec, facts, 1, 0, 0).views, count * 100);
  }
});
test('Historical scores require out-of-time skill and suppress incomplete profit', () => {
  const rows = Array.from({ length: 300 }, (_, i) => ({
    segment: i % 2 ? 'phone' : 'shop',
    stamp: i * 86400,
    won: i % 2 ? i % 10 !== 1 : i % 10 === 0,
    gain: 50,
    sale: 100,
    repeat: false,
  }));
  assert.equal(validate(rows.slice(0, 100)), null);
  assert.equal(validate(rows.map((x) => ({ ...x, segment: 'phone' }))), null);
  const m = validate(rows);
  assert.ok(m && m.error < m.base);
  assert.ok(estimate(m, 'phone', 2).p > estimate(m, 'shop', 2).p);
  assert.equal(estimate(m, 'unknown', 0), null);
  assert.equal(estimate(validate(rows.map((x) => ({ ...x, gain: null }))), 'shop', 0).expected, null);
  assert.equal(estimate(m, 'shop', 200).expected, estimate(m, 'shop', 0).expected - 200);
});
test('No early title winner or winner on a tie', () => {
  const a = { mature: 100, buyers: 40 },
    b = { mature: 100, buyers: 6 };
  assert.equal(winner(a, b), 'a');
  assert.equal(winner(b, a), 'b');
  assert.equal(winner(a, a), null);
  assert.equal(winner(a, { ...b, mature: 49 }), null);
});
test('Match uses approximate distance, capacity, audience and private settlement history', () => {
  const a = { city: 'جم', trade: 'گل', wanted: 'هدیه', audience: 'تولد', lat: '27', lng: '52', capacity: 12 };
  const b = { ...a, seller_id: 'p', trade: 'هدیه', wanted: 'گل', capacity: 6 };
  const x = partnership(a, b, []);
  assert.equal(x.distance, 0);
  assert.equal(x.capacityJoint, 6);
  assert.ok(x.score > partnership(a, { ...b, audience: 'ورزش', lat: null }, []).score);
  assert.ok(x.score > partnership(a, b, [{ peer: 'p', settlement: 'late' }]).score);
  assert.equal(x.score, partnership(a, b, [{ peer: 'other', settlement: 'late' }]).score);
});
test('Landing visits are scoped, counted once, and connected to actual first purchases', async () => {
  const db = client(),
    s = seedUuid('seller:negarin');
  await db.connect();
  try {
    await asClaims(db, ownerOf(s), async () => {
      const one = async (q, v) => (await db.query(q, v)).rows[0];
      const code = (await one('select public.set_storefront(true,null) code')).code;
      const h = (
        await one(
          "insert into public.hub_pages(title,alternate,detail,tool,theme,channel) values('عنوان یک','عنوان دو','راهنمای خرید','gift','jade','instagram') returning id",
        )
      ).id;
      const product = (await one('select id from public.products where is_active and sale_price>0 limit 1'))
        .id;
      const token = 'f29a0203-acff-4621-b123-aaf120474afa';
      const login = (c) => one("select set_config('request.jwt.claims',$1,true)", [JSON.stringify(c)]);
      await login({});
      await asRole(db, 'app_public_actions', async () => {
        for (const open of [false, false, true])
          await one("select public.hub_visit($1,$2,$3,$4,repeat('b',64))", [code, h, token, open]);
        await one("select public.hub_visit('bad',$1,gen_random_uuid(),true,repeat('b',64))", [h]);
        await one("select set_config('app.hub_token',$1,true),set_config('app.hub_page',$2,true)", [
          token,
          h,
        ]);
        assert.equal(
          (
            await one("select public.storefront_request($1,$2,'09121237912','test',false,null) r", [
              code,
              product,
            ])
          ).r,
          'sent',
        );
      });
      await login(ownerOf(seedUuid('seller:arian')));
      assert.equal(await one('select page from public.hub_visits where page=$1', [h]), undefined);
      await login(ownerOf(s));
      const arm = async () => (await experiments(db)).find((x) => x.id === h).arms[0];
      const x = await arm();
      assert.deepEqual([x.arm, x.views, x.forms, x.sent, x.mature], ['b', 1, 1, 1, 0]);
      await asRole(db, 'none', async () => {
        await one("update public.hub_visits set started=now()-interval '16 days' where page=$1", [h]);
        await one(
          "update public.inquiries set created_at=now()-interval '16 days' where id in(select inquiry_id from public.hub_visits where page=$1)",
          [h],
        );
      });
      await one(
        "insert into public.invoices(customer_id,order_number,status,subtotal,total_amount,net_profit,purchased_at) select q.customer_id,gen_random_uuid()::text,'completed',500000,500000,100000,now()-interval '14 days' from public.inquiries q join public.hub_visits v on v.inquiry_id=q.id where v.page=$1",
        [h],
      );
      assert.equal((await arm()).buyers, 1);
    });
  } finally {
    await db.end();
  }
});
