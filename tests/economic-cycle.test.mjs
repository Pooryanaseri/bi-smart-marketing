import { test } from 'node:test';
import assert from 'node:assert/strict';
import { asClaims, asRole, client, ownerOf, expectSqlError } from './helpers.mjs';
import { seedUuid } from '../scripts/seed.mjs';
import { choose } from '../src/modules/acquisition/focus.ts';
import { currentPlan, progress, trackingPlans } from '../src/modules/acquisition/plan.ts';
import { capacityByMode } from '../src/modules/acquisition/balance.ts';
import { coach } from '../src/lib/acquisition-plan.ts';
import { valueReport } from '../src/modules/acquisition/value.ts';
const a = seedUuid('seller:negarin'),
  b = seedUuid('seller:arian');
async function run(f) {
  const db = client();
  await db.connect();
  try {
    await asClaims(db, ownerOf(a), async () => {
      const one = async (s, v) => (await db.query(s, v)).rows[0];
      const day = (await one('select (now() at time zone app.business_tz())::date::text d')).d;
      await one(
        "insert into public.hub_rules(growth_mode) values('project') on conflict(seller_id) do update set growth_mode='project'",
      );
      await f(db, one, day);
    });
  } finally {
    await db.end();
  }
}
const spec = {
  channel: 'offline',
  revenue: 1e9,
  profit: 0,
  ticket: 2e8,
  unit: 2e7,
  risk: 0,
  budget: 1e6,
  contact: 10,
  convert: 20,
  duration: 14,
};
async function plan(db, one, day, age) {
  const { id } = await one(
    'insert into public.acquisition_plans(ends,spec) values($1::date-$2::int+13,$3) returning id',
    [day, age, spec],
  );
  await asRole(db, 'none', () =>
    db.query('update public.acquisition_plans set started=now()-make_interval(days=>$2::int) where id=$1', [
      id,
      age,
    ]),
  );
  return id;
}
async function sale(db, one, age, delay) {
  const { id } = await one(
    "insert into public.customers(code,acquisition_channel) values(gen_random_uuid()::text,'offline') returning id",
  );
  await asRole(db, 'none', () =>
    db.query(
      "insert into public.inquiries(seller_id,customer_id,product_text,channel,created_at) values($1,$2,'test','phone',now()-make_interval(days=>$3::int))",
      [a, id, age],
    ),
  );
  const inv = await one(
    "insert into public.invoices(customer_id,order_number,status,subtotal,total_amount,net_profit,purchased_at) values($1,gen_random_uuid()::text,'completed',200000000,200000000,20000000,now()-make_interval(days=>$2::int)) returning id",
    [id, age - delay],
  );
  await one(
    'insert into public.invoice_items(invoice_id,product_id,quantity,unit_price,cost_price,net_profit) select $1,id,1,200000000,180000000,20000000 from public.products limit 1',
    [inv.id],
  );
  return id;
}
for (const delay of [5, 40])
  test('project day ' + delay + ': five first invoices, known cost, no duplicate ownership', () =>
    run(async (db, one, day) => {
      const id = await plan(db, one, day, 1000);
      let customer;
      for (let i = 0; i < 5; i++) customer = await sale(db, one, 999, delay);
      await sale(db, one, 998, 91);
      const p = await currentPlan(db, day, false, id);
      assert.equal(p.ready, true);
      assert.equal((await trackingPlans(db, day))[0].id, id);
      assert.equal(await currentPlan(db, day), null);
      await one('update public.acquisition_plans set tracking=true where id=$1', [id]);
      const second = await plan(db, one, day, 970);
      await asRole(db, 'none', () =>
        db.query(
          "insert into public.inquiries(seller_id,customer_id,product_text,channel,created_at) values($1,$2,'test','phone',now()-interval '965 days')",
          [a, customer],
        ),
      );
      const f = (await progress(db, id)).facts,
        report = coach(spec, f, p.days, null, 1000000);
      assert.deepEqual(
        [f.converted, f.buyers, f.late, f.sales, report.net, report.sourceNet, report.outstanding],
        [5, 5, delay === 5 ? 0 : 5, 1e9, 99e6, 99e6, 0],
      );
      assert.equal((await progress(db, second)).facts.buyers, 0);
    }),
  );
test('only one running plan and a sales cycle learned from mature invoices is frozen per plan', () =>
  run(async (db, one, day) => {
    const id = await plan(db, one, day, 0);
    await expectSqlError(db, 'update public.acquisition_plans set tracking=true where id=$1', [id], 'P0001');
    for (let i = 0; i < 12; i++) await sale(db, one, 400, 120);
    assert.equal((await one('select app.purchase_window($1) w', [day])).w, 121);
    assert.equal((await currentPlan(db, day)).windowDays, 90);
  }));
test('older buyers cannot cover a project goal, completed and repeatedly blocked efforts rest, economic evidence changes ranking', () => {
  const periods = Array(3).fill({ people: 4, sales: 1200, profit: 300 });
  assert.equal(capacityByMode('project', periods, 1000, 100).covered, false);
  assert.equal(capacityByMode('regular', periods, 1000, 100).covered, true);
  const m = { mode: 'regular', orders: 20, linked: 20 },
    s = { waiting: 0, hasGoal: true, covered: false, rest: 1e9, net: 1e8, hold: '' };
  const pick = (steps, e = {}) => choose(m, s, steps, null, 4, 20, e);
  assert.equal(pick([])[0].key, 'start');
  assert.equal(pick([], { return: { count: 100, net: 1e8 } })[0].key, 'return');
  assert.ok(!pick([{ age: 0, task: 'start', result: 'done' }]).some((t) => t.key === 'start'));
  assert.ok(
    !pick([1, 2].map((age) => ({ age, task: 'start', result: 'failed' }))).some((t) => t.key === 'start'),
  );
});
test('observational report, private costs and operator-only pilot monitoring', () =>
  run(async (db, one, day) => {
    const before = await valueReport(db, day);
    await sale(db, one, 20, 10);
    await one('insert into public.owner_value_costs(through_day,fee,extra) values($1::date-1,15,20)', [day]);
    const after = await valueReport(db, day);
    assert.equal(after.current.linked - (before.current?.linked ?? 0), 1);
    assert.equal(after.saved.fee, 15);
    const login = (c) => one("select set_config('request.jwt.claims',$1,true)", [JSON.stringify(c)]);
    await login(ownerOf(b));
    assert.equal((await valueReport(db, day)).saved, undefined);
    const q =
      "select (j->>'id')::uuid store_id from jsonb_array_elements(public.operator_stores(null)) j where (j->>'id')::uuid=any($1) and j ? 'service_terms' and j ? 'service_minutes'";
    await expectSqlError(db, q, [[a]], '42501');
    await asRole(db, 'none', async () => {
      await db.query('insert into public.platform_operators(user_id) values($1) on conflict do nothing', [
        ownerOf(b).sub,
      ]);
      await db.query('update public.sellers set is_demo=false where id=$1', [a]);
    });
    assert.equal((await one(q, [[a]])).store_id, a);
  }));
