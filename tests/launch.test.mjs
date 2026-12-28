import { latest, recordMeeting, interview, decide } from '../src/modules/support/interview.ts';
import { seedUuid } from '../scripts/seed.mjs';
import { ownerOf } from './helpers.mjs';
import { test } from 'node:test';
import assert from 'node:assert/strict';
import { randomUUID } from 'node:crypto';
import { launch, estimate, saveLaunch, progress, opportunity } from '../src/modules/acquisition/launch.ts';
import { road } from '../src/modules/support/road.ts';
import { readBalance } from '../src/modules/acquisition/balance.ts';
import { firstMonth, trades } from '../src/modules/acquisition/first-month.ts';
import { client, asClaims, asRole, expectSqlError } from './helpers.mjs';
function form(values) {
  const f = new FormData();
  for (const [k, v] of Object.entries({ kind: 'existing', barrier: 'reach', ...values })) f.set(k, v);
  return f;
}
test('no speculative target, separate break-even and cap, no false growth or daily drop', () => {
  assert.throws(() => estimate(form({})));
  assert.throws(() => estimate(form({ cost: 80000, margin: 101 })));
  const a = estimate(
    form({
      kind: 'new',
      baseline: 500,
      days: 25,
      buyers: 10,
      ticket: 1000000,
      desired: '۴۰۰٬۰۰۰٬۰۰۰',
      cost: 80000000,
      margin: 25,
    }),
  );
  assert.deepEqual([a.baseline, a.breakeven, a.target, a.desired], [null, 320000000, 250000000, 400000000]);
  const p = progress({ ...a, orders: 0, actual: 0, elapsed: 14 });
  assert.equal(p.target, 250000000);
  assert.equal(p.behind, true);
  assert.equal(opportunity(p, 0, 0, false), 'display');
  assert.equal(opportunity({ ...p, profit: -5 }, 0, 0, false), 'review');
  assert.equal(opportunity({ ...p, gap: 0 }, 0, 0, false), 'review');
  assert.equal(opportunity({ ...p, expired: true }, 0, 0, false), null);
});
test('day one in every trade sells or creates a lead, no generic questionnaire', () => {
  for (const trade of Object.keys(trades)) {
    const a = firstMonth(
      { trade, mode: 'cold', orders: 0, span: 0, thin: true },
      { age: 0, stock: 0, price: 0, orders: 0, leads: 0 },
      undefined,
      [],
      {},
      false,
    );
    assert.ok(['offer', 'visit', 'display', 'basket', 'quote'].includes(a.action.key));
  }
});
test('support starts before owner login, gap drives acquisition, staff and blocked agents cannot read it', async () => {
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
      const day = (await db.query('select (now() at time zone app.business_tz())::date::text d')).rows[0].d;
      await root("insert into public.sellers(id,name,industry) values($1,'تازه','gold')", [store]);
      await root(
        "insert into public.seller_members(seller_id,user_id,role,support_data) values($1,$2,'support',true),($1,$3,'staff',false)",
        [store, agent, staff],
      );
      const first = form({
        product: 'طلا',
        model: 'project',
        channel: 'web',
        visits: 0,
        budget: 'none',
        start: 'yes',
        agreed: 50000000,
      });
      await recordMeeting(db, day, '', first);
      await assert.rejects(recordMeeting(db, day, '', first));
      assert.equal((await latest(db, day)).answers.model, 'project');
      assert.equal((await launch(db, day)).slow, true);
      await assert.rejects(saveLaunch(db, day, form({ desired: 40000000 })));
      const r = await road(db, day);
      assert.equal(r.next, 'display');
      assert.equal(r.f.trial.gap, 50000000);
      const b = await readBalance(db, day, {
        revenue: { target: null, actual: 0 },
        goal: null,
        days_total: 90,
        days_elapsed: 1,
      });
      assert.equal(b.hasGoal, true);
      assert.equal(b.days, 30);
      await expectSqlError(db, 'update public.launch_goals set target=1', [], '42501');
      await login(staff);
      assert.equal(await latest(db, day), null);
      await expectSqlError(db, "insert into public.store_interviews(answers) values('{}')", [], '42501');
      assert.equal(await launch(db, day), null);
      await expectSqlError(
        db,
        "insert into public.launch_goals(kind,barrier,target) values('new','reach',1)",
        [],
        '42501',
      );
      await login(agent);
      await root(
        "update public.seller_members set support_blocks=array['goal'] where seller_id=$1 and user_id=$2",
        [store, agent],
      );
      assert.equal(await launch(db, day), null);
      assert.equal(await road(db, day), null);
      assert.equal(await latest(db, day), null);
      await root("update public.seller_members set support_blocks='{}' where seller_id=$1 and user_id=$2", [
        store,
        agent,
      ]);
      await root(
        'insert into public.revenue_goals(seller_id,horizon_months,month_start,month_end,target) values($1,3,$2::date,$2::date+89,90000000)',
        [store, day],
      );
      assert.equal(await launch(db, day), null);
      assert.equal((await db.query('select target::int from public.launch_goals')).rows[0].target, 50000000);
    });
  } finally {
    await db.end();
  }
});
test('limited history contributes observed basket size, only in-period sales after discount close the gap', async () => {
  const db = client(),
    store = seedUuid('seller:negarin');
  await db.connect();
  try {
    await asClaims(db, ownerOf(store), async () => {
      const day = (await db.query('select (now() at time zone app.business_tz())::date::text d')).rows[0].d;
      const sql =
        "insert into public.invoices(order_number,status,subtotal,discount_amount,total_amount,net_profit,purchased_at) select gen_random_uuid()::text,'completed',200000,10000,190000,20000,now()-$1::int*interval '1 day' from generate_series(1,$2::int)";
      await db.query(sql, [1, 3]);
      await saveLaunch(db, day, form({ kind: 'limited', desired: 50000000 }));
      const before = await launch(db, day);
      assert.ok(before.ticket > 0);
      await db.query(sql, [0, 1]);
      const after = await launch(db, day);
      assert.equal(after.actual - before.actual, 190000);
      assert.equal(after.gap, Math.max(0, after.target - after.actual));
      assert.equal(after.profit, null);
      await asRole(db, 'none', () =>
        db.query('update public.launch_goals set started=started-30 where seller_id=$1', [store]),
      );
      const expired = await launch(db, day);
      assert.equal(expired.expired, true);
      await db.query(sql, [0, 1]);
      assert.equal((await launch(db, day)).actual, expired.actual);
    });
  } finally {
    await db.end();
  }
});
test('capacity alone never sets a goal and unknown differs from zero', () => {
  const values = {
    product: 'خدمت',
    model: 'booking',
    budget: 'none',
    channel: 'shop',
    days: 26,
    buyers: 20,
    ticket: 500000,
    barrier: 'unknown',
  };
  assert.throws(() => estimate(form(values)));
  assert.throws(() => estimate(form({ cost: 80000000, margin: 25 })));
  const a = estimate(form({ ...values, purchases: 8, agreed: 117000000, desired: 260000000 }));
  assert.deepEqual([a.baseline, a.capacity, a.target], [104000000, 260000000, 117000000]);
  assert.equal(interview(form(values)).visits, null);
  assert.equal(interview(form({ ...values, visits: 0 })).barrier, 'reach');
  assert.throws(() => interview(form({ ...values, visits: 2, purchases: 4 })));
  assert.equal(interview(form({ ...values, visits: 50, purchases: 5 })).barrier, 'convert');
});
test('from no visits to inquiry, first sale and review without repeating ineffective outreach', () => {
  const s = {
    answers: { barrier: 'reach', visits: 0 },
    age: 1,
    requests: 0,
    orders: 0,
    attempts: 0,
    followed: 0,
    matched: 0,
  };
  assert.equal(decide(s).job, 'display');
  assert.equal(decide({ ...s, attempts: 1 }).job, 'intro');
  assert.equal(decide({ ...s, attempts: 2 }).job, 'review');
  assert.equal(decide({ ...s, requests: 1 }).job, 'quote');
  assert.equal(decide({ ...s, orders: 1 }).job, 'source');
});
test('pending interview migration leaves goal and support reads usable', async()=>{
 const db=client();
 await db.connect();
 try {
  await asClaims(db,ownerOf(seedUuid('seller:negarin')),async()=>{
   await asRole(db,'none',()=>db.query('alter table public.store_interviews rename to pending_interviews'));
   assert.equal(await launch(db,'2026-10-01'),null);
   assert.equal((await road(db,'2026-10-01')).canLaunch,false);
  });
 }finally{await db.end()}
});
