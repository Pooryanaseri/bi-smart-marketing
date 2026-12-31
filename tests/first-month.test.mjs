import { test } from 'node:test';
import assert from 'node:assert/strict';
import { seedUuid } from '../scripts/seed.mjs';
import { client, asClaims, tenant, ownerOf, expectSqlError } from './helpers.mjs';
import { firstMonth, readStart, tasks, trades } from '../src/modules/acquisition/first-month.ts';
const m = { trade: 'other', orders: 0, span: 0, thin: true, mode: 'cold' };
const f = { orders: 0, leads: 0, followed: 0, age: 0, days: 0, today: 0, stock: 0, price: 0 };
const p = { trade: 'gold', concern: 'unsure', minutes: 1 };
const get = (facts = {}, events = [], limits = {}, profile = p, model = m) =>
  firstMonth(model, { ...f, ...facts }, profile, events, limits, false);
test('a trade-specific first step with no profile, sales or goal; prior classification wins', () => {
  assert.equal(firstMonth(m, f, undefined, [], {}, false).action.key, 'display');
  for (const trade of Object.keys(trades)) {
    const r = get({}, [], {}, p, { ...m, trade });
    if (trade !== 'other') assert.equal(r.trade, trade);
    assert.ok(r.action.minutes <= 1);
    assert.ok(tasks[r.action.key]);
  }
  assert.match(get().action.text, /وزن/);
  assert.equal(get({}, [], { minutes: 0 }).action, null);
  assert.notEqual(get({}, [], { contacts: true }).action?.key, 'quote');
});
test('cashier observations, time, objections, no duplicate work and handoff', () => {
  assert.equal(get({ price: 3 }).action.key, 'offer');
  assert.equal(get({ stock: 3 }).action.key, 'stock');
  assert.equal(get({ age: 4 }).action.key, 'quote');
  assert.equal(get({ age: 8 }).action.key, 'display');
  assert.equal(get({ age: 17, leads: 3 }).action.key, 'quote');
  assert.equal(get({ age: 24, leads: 4 }, [], {}, { ...p, minutes: 3 }).action.key, 'review');
  for (const result of ['later', 'blocked', 'done'])
    assert.equal(get({}, [{ age: 0, result, task: 'quote' }]).action, null);
  const next = get(
    {},
    [1, 2].map((age) => ({ age, result: 'blocked', task: 'quote' })),
  );
  assert.equal(next.help, true);
  assert.notEqual(next.action.key, 'quote');
  assert.equal(get({ days: 8, orders: 17 }, [], {}, p, { ...m, orders: 17, span: 9 }), null);
});
test('owner preferences and action coexist without repeat, leakage or staff access', async () => {
  const db = client();
  await db.connect();
  const a = seedUuid('seller:negarin'),
    b = seedUuid('seller:arian');
  try {
    await asClaims(db, ownerOf(a), async () => {
      const q = async (s, v) => (await db.query(s, v)).rows[0];
      const day = (await q('select (now() at time zone app.business_tz())::date::text d')).d;
      await q("insert into public.first_month(trade,concern,minutes) values('gold','unsure',1)");
      const go = () => readStart(db, day, m, {}, false);
      assert.equal((await go()).trade, 'gold');
      const log =
        "insert into public.first_month(task,result) values('quote',$1) on conflict(seller_id,day) do update set task=excluded.task,result=excluded.result where first_month.result is null";
      await q(log, ['done']);
      await q(log, ['later']);
      assert.equal((await go()).today.result, 'done');
      for (const claims of [tenant(a), ownerOf(b)]) {
        await q("select set_config('request.jwt.claims',$1,true)", [JSON.stringify(claims)]);
        assert.equal((await q('select count(*)::int n from public.first_month')).n, 0);
      }
      await q("select set_config('request.jwt.claims',$1,true)", [JSON.stringify(tenant(a))]);
      await expectSqlError(
        db,
        "insert into public.first_month(task,result) values('listen','done')",
        [],
        '42501',
      );
    });
  } finally {
    await db.end();
  }
});

test('retail cosmetics, perfume and appointment businesses receive distinct first steps',()=>{
  const copy=trade=>firstMonth({...m,trade},f,undefined,[],{},false).action.text;
  assert.match(copy('beauty'),/محصول/);
  assert.match(copy('perfume'),/رایحه/);
  assert.match(copy('salon'),/نوبت/);
  assert.doesNotMatch(copy('beauty')+copy('perfume'),/نوبت/);
});
