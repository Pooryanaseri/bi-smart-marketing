import { test } from 'node:test';
import assert from 'node:assert/strict';
import { interview } from '../src/modules/support/interview.ts';
import { planRoad, signal } from '../src/modules/support/road.ts';
import { automatic } from '../src/modules/support/start.ts';
function run(extra = {}, facts = {}, last) {
  const form = new FormData();
  for (const [k, v] of Object.entries({
    product: 'کفش',
    model: 'repeat',
    channel: 'shop',
    budget: 'none',
    barrier: 'unknown',
    responsible: 'مالک',
    auto: 'yes',
    ...extra,
  }))
    form.set(k, v);
  const a = interview(form);
  const session = {
    id: 'a',
    answers: a,
    age: 1,
    requests: 0,
    orders: 0,
    attempts: 0,
    blocked: 0,
    pending: 0,
    conflict: a.conflict,
  };
  return {
    ...planRoad(
      { staff: 1, days: 0, price: 0, lost: 0, requests: 0, orders: 0, age: 1, todo: 0, session, ...facts },
      last,
      0,
      '2026-12-28',
    ),
    edit: true,
    allowed: true,
  };
}
test('first move reflects concern and constraints, including owner-only stores', () => {
  assert.equal(run().next, 'capture');
  assert.equal(run({ version: '93', visits: 50, purchases: 5 }).f.session.answers.evidence, 'unknown');
  assert.equal(
    run({ version: '93', visits: 50, purchases: 5, previousVisits: 40, previousPurchases: 10 }).f.session
      .answers.evidence,
    'convert',
  );
  assert.equal(run({ version: '93', priority: 'return', action: 'basket', confirmed: 'yes' }).next, 'review');
  assert.equal(run({ version: '93', historyGood: 'source' }).next, 'source');
  assert.equal(run({ barrier: 'return' }).next, 'booking');
  assert.equal(run({ model: 'periodic', cycle: 90 }).next, 'booking');
  assert.equal(run({ model: 'booking' }, { staff: 0, owners: 1 }).next, 'booking');
  assert.equal(run({ barrier: 'basket', failed: 'فروش مکمل جواب نداده' }).next, 'review');
  assert.equal(run({ barrier: 'basket', historyBad: 'basket' }).next, 'review');
  assert.equal(run({ barrier: 'convert', cause: 'stock', proof: 'seen' }).next, 'stock');
  assert.equal(run({ barrier: 'convert', cause: 'price', proof: 'guess' }).next, 'review');
  assert.equal(run({ priority: 'cash' }).next, 'review');
  assert.equal(run({ readiness: 'blocked' }).next, 'handoff');
  assert.equal(automatic(run({ version: '93', barrier: 'basket' })), false);
  assert.equal(run({ visits: 50, purchases: 5, barrier: 'reach' }).next, 'review');
  assert.equal(signal('booking', { afterBookings: 0, afterSales: 5, afterRequests: 7 }), 0);
  assert.equal(signal('booking', { afterBookings: 2 }), 2);
});
test('review does not recycle a completed action or treat a blocked action as success', () => {
  const last = { task: 'basket', result: 'done', age: 4, reviewDays: 3, meetingId: 'a' };
  for (const [n, decision] of [
    [0, 'adjust'],
    [1, 'continue'],
    [3, 'expand'],
  ]) {
    const r = run(
      { barrier: 'basket', readiness: 'ready' },
      { afterBasket: n, afterBasketDays: Math.min(n, 3) },
      last,
    );
    assert.equal(r.decision, decision);
    assert.equal(automatic(r), false);
    assert.equal(r.next, 'review');
  }
  assert.equal(
    run({ barrier: 'basket' }, { afterBasket: 4 }, { ...last, result: 'blocked' }).decision,
    'stop',
  );
  assert.equal(run({ barrier: 'basket' }, { afterBasket: 0 }, { ...last, age: 1 }).decision, 'wait');
});

import { client, asClaims, asRole } from './helpers.mjs';
import { randomUUID } from 'node:crypto';
import { recordMeeting } from '../src/modules/support/interview.ts';
import { dispatch, road, currentWork } from '../src/modules/support/road.ts';
test('sole owner confirms an appointment without exposing interview notes or creating duplicate jobs', async () => {
  const db = client(),
    store = randomUUID(),
    owner = randomUUID(),
    agent = randomUUID();
  await db.connect();
  try {
    await asClaims(db, { sub: agent, seller_id: store, role: 'authenticated' }, async () => {
      const root = (sql, p) => asRole(db, 'none', () => db.query(sql, p));
      const login = (sub) =>
        db.query("select set_config('request.jwt.claims',$1,true)", [
          JSON.stringify({ sub, seller_id: store, role: 'authenticated' }),
        ]);
      await root("insert into public.sellers(id,name,industry) values($1,'بدون سابقه','beauty')", [store]);
      await root(
        "insert into public.seller_members(seller_id,user_id,role,support_data) values($1,$2,'support',true),($1,$3,'owner',false)",
        [store, agent, owner],
      );
      const day = (await db.query('select (now() at time zone app.business_tz())::date::text d')).rows[0].d;
      const form = new FormData();
      for (const [k, v] of Object.entries({
        version: '93',
        priority: 'return',
        barrier: 'unknown',
        product: 'خدمت',
        model: 'periodic',
        cycle: '۹۰',
        reviewDays: '۳',
        channel: 'shop',
        budget: 'none',
        responsible: 'مالک',
        readiness: 'ready',
        action: 'booking',
        auto: 'yes',
        concern: 'خصوصی',
        source: 'دفتر',
        outcome: 'نوبت',
        test: 'تغییر زمان',
      }))
        form.set(k, v);
      await assert.rejects(recordMeeting(db, day, '', form));
      form.set('confirmed', 'yes');
      await recordMeeting(db, day, '', form);
      assert.equal(await dispatch(db, day), true);
      await login(owner);
      const task = await currentWork(db, day);
      assert.equal(task.task, 'booking');
      assert.equal(task.reviewDays, 3);
      assert.doesNotMatch(task.instruction, /خصوصی/);
      assert.equal(
        (
          await db.query("update public.shop_work set result='done',appointment=$1::date+90 where id=$2", [
            day,
            task.id,
          ])
        ).rowCount,
        1,
      );
      await login(agent);
      const r = await road(db, day);
      assert.equal(r.evidence, 1);
      assert.equal(r.decision, 'wait');
      assert.equal(await dispatch(db, day), false);
    });
  } finally {
    await db.end();
  }
});
