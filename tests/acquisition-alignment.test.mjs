import { client, asClaims, ownerOf, asRole } from './helpers.mjs';
import { seedUuid } from '../scripts/seed.mjs';
import { details } from '../src/modules/hub/data.ts';
import { progress } from '../src/modules/acquisition/plan.ts';
import { coach } from '../src/lib/acquisition-plan.ts';
import { lift } from '../src/modules/hub/attribution.ts';
import assert from 'node:assert/strict';
import test from 'node:test';
test('Follow-up, re-entry after refusal and first-sale credit across distinct landing pages', async () => {
  const db = client(),
    s = seedUuid('seller:negarin');
  await db.connect();
  try {
    await asClaims(db, ownerOf(s), async () => {
      const one = async (sql, v) => (await db.query(sql, v)).rows[0];
      const admin = (sql, v) => asRole(db, 'none', () => db.query(sql, v));
      const day = (await one("select (now() at time zone 'Asia/Tehran')::date::text d")).d;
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
      const plan = (
        await admin(
          "insert into public.acquisition_plans(seller_id,started,ends,spec) values($1,now()-interval '2 days',current_date+15,$2) returning id",
          [s, spec],
        )
      ).rows[0].id;
      const code = (await one('select public.set_storefront(true,null) code')).code;
      let h = (
        await one(
          "insert into public.hub_pages(title,detail,tool,theme,channel) values('کمپین','تست عملکرد','gift','jade','instagram') returning id",
        )
      ).id;
      const product = (await one('select id from public.products where is_active and sale_price>0 limit 1'))
        .id;
      const submit = async (phone) => {
        await one("select set_config('app.hub_page',$1,true),set_config('request.jwt.claims','{}',true)", [
          h,
        ]);
        const t = await asRole(db, 'app_public_actions', () =>
          one("select public.storefront_request($1,$2,$3,'نمونه',false,null) r", [code, product, phone]),
        );
        await one("select set_config('request.jwt.claims',$1,true)", [JSON.stringify(ownerOf(s))]);
        return t.r;
      };
      for (const [i, stage] of ['lost', 'later', 'ready'].entries()) {
        await submit('0912001230' + i);
        const { id } = await one(
          'select q.id from public.inquiries q join public.customers c on q.customer_id=c.id where right(c.phone,7)=$1',
          ['001230' + i],
        );
        await admin("update public.inquiries set created_at=now()-interval '1 hour' where id=$1", [id]);
        await one(
          "insert into public.hub_contacts(inquiry_id,stage,due) values($1,$2,case when $2='lost' then null when $2='later' then (now() at time zone 'Asia/Tehran')::date+3 else (now() at time zone 'Asia/Tehran')::date end)",
          [id, stage],
        );
      }
      let info = await details(db, day, 0),
        act = await progress(db, plan);

      assert.deepEqual(
        [info.hint.due, act.facts.waiting, act.facts.pipeline, act.queue.length, act.facts.people],
        [1, 1, 1, 1, 3],
      );
      const ready = act.queue[0];
      await one("select public.update_inquiry($1,'thinking',true)", [ready.inquiry]);
      assert.equal((await details(db, day, 1)).hint.due, 0);
      assert.equal((await progress(db, plan)).facts.waiting, 0);
      assert.equal(await submit('09120012300'), 'sent');
      assert.equal((await details(db, day, 1)).hint.due, 1);
      assert.equal((await progress(db, plan)).facts.waiting, 1);
      const sale = async (id) =>
        one(
          "insert into public.invoices(customer_id,order_number,status,subtotal,total_amount,net_profit,purchased_at) values($1,gen_random_uuid()::text,'completed',500000,500000,100000,now())",
          [id],
        );
      await admin("update public.inquiries set created_at=now()-interval '200 days' where customer_id=$1", [
        ready.id,
      ]);
      await sale(ready.id);
      assert.equal((await details(db, day, 1)).pages[0].buyers, 0);
      const first = h;
      await submit('09120012305');
      const person = (await one("select id from public.customers where right(phone,7)='0012305'")).id;
      await admin("update public.inquiries set created_at=now()-interval '1 hour' where customer_id=$1", [
        person,
      ]);
      h = (
        await one(
          "insert into public.hub_pages(title,detail,tool,theme,channel,window_days) values('کمپین دوم','صفحه دوم','gift','jade','telegram',2) returning id",
        )
      ).id;
      await submit('09120012305');
      await submit('09120012305');
      await sale(person);
      await submit('09120012306');
      const late = (await one("select id from public.customers where right(phone,7)='0012306'")).id;
      await admin("update public.inquiries set created_at=now()-interval '2 days' where customer_id=$1", [
        late,
      ]);
      await sale(late);
      const pages = (await details(db, day, 1)).pages;
      const a = pages.find((x) => x.id === first),
        b = pages.find((x) => x.id === h);
      assert.deepEqual(
        [a.firsts, a.assists, a.buyers, b.buyers, b.sale, a.shared, b.shared, b.requests],
        [1, 1, 0, 1, 500000, 250000, 250000, 2],
      );
      assert.equal(
        (await one('select acquisition_channel from public.customers where id=$1', [person]))
          .acquisition_channel,
        'instagram',
      );
      const m = (
        await admin(
          "insert into public.campaigns(seller_id,name,objective,audience,message,channel,status,starts_at) values($1,'first-sale-test','onboarding','{}','hello','sms','draft',now()-interval '10 days') returning id",
          [s],
        )
      ).rows[0].id;
      await admin(
        "insert into public.campaign_assignments(seller_id,campaign_id,customer_id,group_name,bucket,segment,assigned_at) select $1,$2,id,'treatment',80,'test',now()-interval '11 days' from public.customers where id=$3",
        [s, m, person],
      );
      await admin(
        "update public.campaigns set status='approved',risk='{}',requires_approval=false where id=$1",
        [m],
      );
      await admin("update public.campaigns set status='running' where id=$1", [m]);
      const trial = (await details(db, day, 1)).trials.find((x) => x.name === 'first-sale-test');
      assert.deepEqual([trial.nt, trial.nc, trial.bt, trial.effect], [1, 0, 0, null]);
    });
  } finally {
    await db.end();
  }
});
test('Do not infer lift from small, contaminated, unfinished or uncertain trials', () => {
  const x = { nt: 100, nc: 100, bt: 50, bc: 10, clean: true, mature: true };
  assert.deepEqual(lift(x), { baseline: 0.1, delta: 0.4, clear: true });
  for (const p of [{ clean: false }, { mature: false }, { nc: 29 }]) assert.equal(lift({ ...x, ...p }), null);
  assert.equal(lift({ ...x, bt: 11 }).clear, false);
});
test('Headcount alone is insufficient and costs, spend and risk constrain the goal', () => {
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

  const f = { buyers: 10, gain: 45000000, sales: 180000000, waiting: 0, stock: 0, price: 0, people: 100 };
  const check = (patch = {}, spent = 10000000) => coach(spec, { ...f, ...patch }, 15, 200, spent);
  assert.equal(check().outstanding, 4);
  assert.equal(check().net, 30000000);
  assert.equal(check().achieved, false);
  const sales = 300000000;
  assert.equal(check({ sales }).achieved, true);
  assert.equal(check({ sales, gain: 6000000 }).outstanding, 2);
  assert.equal(check({ sales }, 21000000).achieved, false);
  for (const c of [check({ sales }, null), check({ sales, costMissing: 1 }), check({ gain: null })]) {
    assert.equal(c.achieved, false);
    assert.equal(c.net, null);
    assert.equal(c.daily, 0);
  }
});
