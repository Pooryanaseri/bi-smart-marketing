import { test } from 'node:test';
import assert from 'node:assert/strict';
import { asClaims, asRole, client, ownerOf, tenant } from './helpers.mjs';
import { seedUuid } from '../scripts/seed.mjs';
import { lead, observed, quickLead, todayContext } from '../src/modules/acquisition/shop-floor.ts';
import { feeFor } from '../src/modules/acquisition/value.ts';
import { choose } from '../src/modules/acquisition/focus.ts';
const a = seedUuid('seller:negarin');
async function run(fn) {
  const db = client();
  await db.connect();
  try {
    await asClaims(db, ownerOf(a), async () => {
      const one = async (s, v) => (await db.query(s, v)).rows[0];
      const root = (s, v) => asRole(db, 'none', () => one(s, v));
      const day = (await one('select (now() at time zone app.business_tz())::date::text d')).d;
      await fn({ db, one, root, day });
    });
  } finally {
    await db.end();
  }
}
test('fee allocated across renewals once, missing periods unknown, staff cannot read amounts', () =>
  run(async ({ db, one, root }) => {
    await root(
      "insert into public.store_term_costs values($1,'2000-01-01','2000-01-11',1000),($1,'2000-01-11','2000-01-21',2000)",
      [a],
    );
    const fee = () => feeFor(db, '2000-01-06', '2000-01-16');
    assert.equal(await fee(), 1500);
    assert.equal(await feeFor(db, '2000-01-01', '2000-01-22'), null);
    await one("select set_config('request.jwt.claims',$1,true)", [JSON.stringify(tenant(a))]);
    assert.equal(await fee(), null);
  }));
test('quick follow-up preserves details and cannot be replayed; POS counts only the first receipt', () =>
  run(async ({ db, one, root, day }) => {
    assert.equal((await todayContext(db, day)).store, a);
    const { id } = await one(
      'insert into public.customers(code) values(gen_random_uuid()::text) returning id',
    );
    const ask = await root(
      "insert into public.inquiries(seller_id,customer_id,product_text,channel,created_at) values($1,$2,'test','phone',now()-interval '90 days') returning id",
      [a, id],
    );
    await one(
      "insert into public.hub_contacts(inquiry_id,stage,deal,due) values($1,'ready',1000,$2::date-300)",
      [ask.id, day],
    );
    const x = await lead(db, day);
    assert.equal(x.id, ask.id);
    assert.equal(await quickLead(db, day, x.id, x.version, 'later'), true);
    assert.equal(await quickLead(db, day, x.id, x.version, 'later'), false);
    assert.equal(
      (await one('select deal::int d from public.hub_contacts where inquiry_id=$1', [x.id])).d,
      1000,
    );
    await one('update public.hub_contacts set due=$2::date-300 where inquiry_id=$1', [x.id, day]);
    assert.equal(await quickLead(db, day, x.id, (await lead(db, day)).version, 'answered'), true);
    await root("update public.inquiries set followed_up_at=now()-interval '2 days' where id=$1", [x.id]);
    const before = await observed(db, day);
    for (let i = 0; i < 2; i++)
      await one(
        "insert into public.invoices(customer_id,order_number,status,subtotal,total_amount,net_profit,purchased_at) values($1,gen_random_uuid()::text,'completed',200000,200000,20000,now()-interval '1 day')",
        [id],
      );
    const after = await observed(db, day);
    assert.equal(after.buyers - before.buyers, 1);
    assert.equal(after.sales - before.sales, 200000);
  }));
test('daily list respects short days, blocked contacts, and keeps overdue work visible', () => {
  const pick = (waiting, limits, steps = []) =>
    choose(
      { mode: 'regular', orders: 30, linked: 30 },
      { waiting, hasGoal: true, covered: false, hold: '' },
      steps,
      null,
      4,
      0,
      {},
      limits,
    );
  assert.deepEqual(pick(2, { minutes: 0 }), []);
  assert.deepEqual(pick(0, {minutes:2}), []);
  assert.deepEqual(pick(0, {}, ['start','return','check'].map(task=>({task,age:0,result:'done'}))), []);
  assert.deepEqual(pick(0, {minutes:5}, [{task:'return',age:0,result:'done'}]), []);
  assert.equal(pick(0, { minutes: 5 }).length, 1);
  assert.ok(!pick(0, { contacts: true }).some((x) => x.key === 'return'));
  assert.equal(pick(2, {}, [{ task: 'due', age: 0, result: 'blocked', obstacle: 'time' }]).length, 1);
});
import { sumResourceDays } from '../src/lib/growth-outcome.ts';
test('only confirmed daily entries supply totals without inventing unknown time or fee', () => {
  assert.deepEqual(
    sumResourceDays([
      { day: '2026-10-01', cash: 0, minutes: 20 },
      { day: '2026-10-02', cash: 50000, minutes: 5 },
    ]),
    { cash: 50000, minutes: 25 },
  );
  assert.throws(() => sumResourceDays([]));
  assert.throws(() => sumResourceDays([{ cash: 100, minutes: undefined }]));
});

test('owner can compare matched periods without mixing collections with sales',()=>run(async({db,one,day})=>{
  const {valueReport}=await import('../src/modules/acquisition/value.ts');
  await one('insert into public.owner_real_sales(through_day,due,received,mg) values($1::date-1,200,120,3500),($1::date-29,100,90,4500)',[day]);
  const r=await valueReport(db,day);
  assert.deepEqual(r.periods.map(p=>[p.due-p.received,p.mg]),[[80,3500],[10,4500]]);
  await assert.rejects(one('insert into public.owner_real_sales(through_day,due,received) values($1,1,2)',[day]),/check constraint/);
}));

test('open follow-ups survive a busy register, history stays bounded, completed contacts leave both lists', () =>
  run(async ({db,root}) => {
    const { inquiryLists } = await import('../src/modules/inquiries/index.ts');
    const { id } = await root(`insert into public.inquiries(seller_id,channel,product_text,contact_handle,created_at)
      values($1,'phone','پیگیری','demo',now()-interval '1 hour') returning id`,[a]);
    await root(`insert into public.inquiries(seller_id,channel,product_text,followed_up_at)
      select $1,'phone','انجام شد',now() from generate_series(1,201)`,[a]);
    const entry = r => r.id === id;
    const screen = await inquiryLists(db);
    assert.equal(screen.rows.length,50);
    assert.ok(!screen.rows.some(entry));
    assert.equal(screen.manual.filter(entry).length,1);
    assert.ok((await inquiryLists(db,0)).manual.some(entry));
    await root('update public.inquiries set followed_up_at=now() where id=$1',[id]);
    assert.ok(!(await inquiryLists(db)).manual.some(entry));
    assert.ok(!(await inquiryLists(db,0)).manual.some(entry));
  }));

test('all receipt forms reject incomplete rows and never silently truncate a basket', async () => {
  const { saleLines } = await import('../src/modules/accounting/sale.ts');
  const row = { product_id:a, quantity:'۲', unit_price:'۱۰٬۰۰۰', discount_amount:'۵۰۰' };
  assert.deepEqual(saleLines([row]),[{product_id:a,quantity:2,unit_price:10000}]);
  assert.equal(saleLines([row],true)[0].discount_amount,500);
  for (const bad of [{quantity:0},{quantity:1.5},{unit_price:-1},{product_id:null}])
    assert.throws(()=>saleLines([row,{...row,...bad}]));
  assert.throws(()=>saleLines(Array(51).fill(row)));
  assert.throws(()=>saleLines(Array(101).fill(row),true));
});
