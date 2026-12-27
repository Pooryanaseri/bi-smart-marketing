import { test } from 'node:test';
import assert from 'node:assert/strict';
import { amount, netRange, portfolio } from '../src/lib/commercial.ts';
import { choose } from '../src/modules/acquisition/focus.ts';
import { asClaims, asRole, client, ownerOf, expectSqlError } from './helpers.mjs';
import { seedUuid } from '../scripts/seed.mjs';
import { pipeline } from '../src/modules/acquisition/adaptive.ts';
import { evidence } from '../src/modules/acquisition/balance.ts';
const a = seedUuid('seller:negarin'),
  b = seedUuid('seller:arian');
async function run(f) {
  const db = client();
  await db.connect();
  try {
    await asClaims(db, ownerOf(a), () => f(db, async (s, v) => (await db.query(s, v)).rows[0]));
  } finally {
    await db.end();
  }
}
test('fee and execution cost only once, no implicit zero, portfolio includes staff time', () => {
  assert.equal(amount('۲٬۴۰۰'), 2400);
  assert.equal(amount('۲٬۴'), null);
  assert.equal(amount(''), null);
  assert.equal(netRange(100, 50, 150, null, 0), null);
  assert.deepEqual(netRange(100, 50, 150, 60, 10), { estimate: 30, lower: -20, upper: 80 });
  const p = portfolio([
    {
      agent: 'a',
      minutes: 30,
      hourly: '100',
      earned: '500',
      other_cost: '10',
      marketing: '15',
      renewal: 'renewed',
    },
  ]);
  assert.equal(p.net, 425);
  assert.equal(p.due, 1);
});
test('overdue outranks activity, no repeat for projects, blocked work prompts review', () => {
  const m = { mode: 'project', orders: 30, linked: 30 },
    b = { waiting: 4, hasGoal: true, covered: false, hold: 'risk' };
  const pick = (s, steps = []) => choose(m, s, steps, null, 4, 0);
  assert.equal(pick(b)[0].key, 'due');
  assert.ok(pick(b).length <= 3);
  assert.equal(pick({ ...b, waiting: 0 })[0].key, 'trial');
  const open = { ...b, waiting: 0, hold: '' };
  assert.ok(!pick(open).some((x) => x.key === 'return'));
  assert.equal(pick(open, [{ age: 1, task: 'start', result: 'blocked' }])[0].key, 'review');
});
test('project: day 40 purchase counts once in mature 90 day window and recall is suppressed', () =>
  run(async (db, one) => {
    const day = (await one('select (now() at time zone app.business_tz())::date::text d')).d;
    await one(
      "insert into public.hub_rules(growth_mode) values('project') on conflict(seller_id) do update set growth_mode='project'",
    );
    const read = () => evidence(db, day, 30, 1e9, null);
    const before = await read();
    assert.equal(before.windowDays, 90);
    assert.equal((await one('select count(*)::int n from public.call_list($1,5)', [day])).n, 0);
    for (let i = 0; i < 5; i++) {
      const q = (
        await one('select public.record_inquiry($1::jsonb) r', [
          JSON.stringify({ channel: 'in_store', phone: '0912200294' + i, product_text: 'کابینت' }),
        ])
      ).r;
      await asRole(db, 'none', () =>
        db.query("update public.inquiries set created_at=now()-interval '145 days' where id=$1", [
          q.inquiry_id,
        ]),
      );
      await one(
        "insert into public.hub_contacts(inquiry_id,stage,deal,decision_on,due) values($1,'ready',200000000,$2::date-5,$2::date-5)",
        [q.inquiry_id, day],
      );
      await one(
        "insert into public.invoices(customer_id,order_number,status,subtotal,total_amount,net_profit,purchased_at) values($1,gen_random_uuid()::text,'completed',200000000,200000000,20000000,now()-interval '105 days')",
        [q.customer_id],
      );
    }
    const after = await read();
    assert.equal(after.rates.leads - before.rates.leads, 5);
    assert.equal(after.rates.won - before.rates.won, 5);
    assert.ok((await pipeline(db, day)).won >= 5);
  }));
test('daily step is idempotent and ledger limited to operators', () =>
  run(async (db, one) => {
    const save =
      "insert into public.growth_steps(task,result) values('due',$1) on conflict(seller_id,day,task) do update set result=excluded.result";
    await one(save, ['done']);
    await one(save, ['helpful']);
    assert.equal((await one('select count(*)::int n from public.growth_steps')).n, 1);
    const login = (c) => one("select set_config('request.jwt.claims',$1,true)", [JSON.stringify(c)]);
    await login(ownerOf(b));
    assert.equal(await one('select * from public.growth_steps'), undefined);
    const add =
      "insert into public.service_months(store_id,period,agent,earned,marketing,other_cost,minutes,hourly,renewal) values($1,'2026-12-01','staff',110,0,0,60,10,'new')";
    await expectSqlError(db, add, [a], '42501');
    await login(ownerOf(a));
    await asRole(db, 'none', () =>
      db.query('insert into public.platform_operators(user_id) values($1) on conflict do nothing', [
        ownerOf(a).sub,
      ]),
    );
    await one(add, [b]);
    await login(ownerOf(b));
    assert.equal(await one('select * from public.service_months'), undefined);
  }));
test('a change in model applies to cached goals and removes the associated financial potential', () =>
  run(async (db, one) => {
    const plan = async () =>
      (
        await one('select public.goal_plan($1,$2) p', [
          '2026-10-01',
          JSON.stringify([{ horizon: 1, start: '2026-09-23', end: '2026-10-22' }]),
        ])
      ).p.periods[0].proposal;
    await one(
      "insert into public.hub_rules(growth_mode) values('regular') on conflict(seller_id) do update set growth_mode='regular'",
    );
    const original = await plan();
    const removed = original.levers.filter((x) => ['calls', 'winback'].includes(x.key));
    assert.equal(removed.length, 2);
    await one("update public.hub_rules set growth_mode='project'");
    const project = await plan();
    assert.ok(!project.levers.some((x) => ['calls', 'winback'].includes(x.key)));
    assert.equal(project.monthly_total, original.monthly_total - removed.reduce((s, x) => s + x.monthly, 0));
    await one("update public.hub_rules set growth_mode='regular'");
    assert.deepEqual((await plan()).levers, original.levers);
  }));
