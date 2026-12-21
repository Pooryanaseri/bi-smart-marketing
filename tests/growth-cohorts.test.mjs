import test from 'node:test';
import assert from 'node:assert/strict';
import { client, asClaims, asRole, ownerOf } from './helpers.mjs';
import { seedUuid } from '../scripts/seed.mjs';
import { registerGroups, checkGroups, inspect } from '../src/modules/coaching/cohorts.ts';
test('cohorts require balanced historical activity, comparable trends and no campaign', () => {
  const rows = Array.from({ length: 20 }, (_, i) => ({
    id: String(i),
    profits: [100, 100, 100],
    valid: true,
    stable: true,
  }));
  assert.equal(inspect(rows, false), '');
  rows[0].contaminated = true;
  assert.match(inspect(rows, false), /کمپین/);
  rows[0].contaminated = false;
  rows[0].priorToday = true;
  assert.ok(inspect(rows, false));
  rows.slice(0, 10).forEach((b) => (b.profits[1] = 115));
  assert.match(inspect(rows, true), /روند/);
});
test('registered customer arms use scoped receipts, not self reported profit, and catch overlap and late edits', async () => {
  const db = client();
  await db.connect();
  const a = seedUuid('seller:negarin');
  try {
    await asClaims(db, ownerOf(a), async () => {
      const start = '2023-02-01';
      const insert = async (days, limit = 20) =>
        asRole(db, 'none', async () => {
          await db.query(
            `WITH sample AS (INSERT INTO public.invoices(seller_id,customer_id,order_number,status,subtotal,total_amount,net_profit,purchased_at)
 SELECT $1,id,'test-'||gen_random_uuid()::text,'completed',50000,50000,10000,app.day_start($2::date+d)+interval '11 hours'
 FROM (SELECT id FROM public.customers WHERE seller_id=$1 AND code LIKE 'qa-group-%' ORDER BY code LIMIT $4) c
 CROSS JOIN unnest($3::int[]) d RETURNING id)
 INSERT INTO public.invoice_items(seller_id,invoice_id,product_id,quantity,unit_price,cost_price,net_profit)
 SELECT $1,id,(SELECT id FROM public.products WHERE seller_id=$1 LIMIT 1),1,50000,40000,10000 FROM sample`,
            [a, start, days, limit],
          );
        });
      await asRole(db, 'none', async () =>
        db.query(
          "INSERT INTO public.customers(seller_id,code) SELECT $1,'qa-group-'||i FROM generate_series(10,29)i",
          [a],
        ),
      );
      await insert([-14, -7]);
      const codes = Array.from({ length: 20 }, (_, i) => 'qa-group-' + (10 + i));
      const form = new FormData();
      for (const key of ['price', 'basket']) {
        form.set('group_' + key + '_test', codes.slice(0, 10).join('،'));
        form.set('group_' + key + '_control', codes.slice(10).join(','));
      }
      await assert.rejects(registerGroups(db, form, ['price', 'basket'], start), /مشترک/);
      const trial=new FormData();
      trial.set('random_price','yes');
      trial.set('group_price_test',codes.join(','));
      await assert.rejects(registerGroups(db,trial,['price'],start),/حداقل سود/);
      trial.set('minimum_price','۱۵۰۰۰');
      const randomized=await registerGroups(db,trial,['price'],start);
      assert.deepEqual([...randomized.price.allocation].sort(),codes);
      assert.equal(randomized.price.minimum,15000);
      const groups = await registerGroups(db, form, ['price'], start);
      form.set('group_price_test', codes.slice(1, 11).join(','));
      await assert.rejects(registerGroups(db, form, ['price'], start));
      await insert([1]);
      await insert([2], 10);
      const plan = { groups, started: start, due: '2023-02-07', minuteValue: 1000 };
      const parts = [{ key: 'price', data: { cash: 5000, minutes: 5, after: 1 } }];
      await checkGroups(db, plan, parts, '2023-02-08');
      assert.equal(parts[0].checked, 10);
      assert.equal(parts[0].net, 90000);
      const assigned=[{key:'price',data:{cash:5000,minutes:5}}];
      await checkGroups(db,{...plan,groups:randomized},assigned,'2023-02-08');
      const treated=randomized.price.allocation.slice(0,10).filter(k=>codes.indexOf(k)<10).length;
      assert.equal(assigned[0].net,(2*treated-10)*10000-10000);
      assert.equal(assigned[0].interval,undefined);
      assert.equal(assigned[0].randomized,true);
      await insert([-2], 1);
      await checkGroups(db, plan, parts, '2023-02-09');
      assert.equal(parts[0].net, undefined);
      assert.ok(parts[0].issue);
    });
  } finally {
    await db.end();
  }
});
