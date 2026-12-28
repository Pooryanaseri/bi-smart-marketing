import { latest, recordMeeting, interview, decide } from '../src/modules/support/interview.ts';
import { test } from 'node:test';
import assert from 'node:assert/strict';
import { randomUUID } from 'node:crypto';
import { launch, estimate } from '../src/modules/acquisition/launch.ts';
import { road, dispatch, currentWork } from '../src/modules/support/road.ts';
import { paths, firstWin, automatic } from '../src/modules/support/start.ts';
import { client, asClaims, asRole, expectSqlError } from './helpers.mjs';
function form(values) {
  const f = new FormData();
  for (const [k, v] of Object.entries({
    kind: 'existing',
    barrier: 'basket',
    product: 'کفش',
    model: 'repeat',
    channel: 'shop',
    budget: 'none',
    responsible: 'صندوق',
    ...values,
  }))
    f.set(k, v);
  return f;
}
test('interview distinguishes empty, closed, missing, low conversion and price effects', () => {
  const a = interview(form({ visits: '۵۰', purchases: '۵', barrier: 'reach' }));
  assert.equal(a.conflict, true);
  assert.equal(a.evidence, 'convert');
  assert.equal(interview(form({})).visits, null);
  assert.equal(interview(form({ visits: 0 })).visits, 0);
  assert.equal(interview(form({ visits: 50, purchases: 5, model: 'credit' })).evidence, 'unknown');
  for (const [state, job] of Object.entries({
    closed: 'review',
    missing: 'handoff',
    offline: 'handoff',
    unverified: 'handoff',
    none: 'display',
    visited: 'offer',
  }))
    assert.equal(decide({ state, orders: 0, requests: 0, answers: interview(form({})) }).job, job);
  assert.equal(decide({ priceOnly: true, orders: 1, answers: a }).job, 'review');
  assert.equal(firstWin({ answers: interview(form({})), multi: 1 }).done, true);
});
test('targets use the same period, separate alternatives, reject impossible capacity', () => {
  const f = form({ duration: 90, days: 60, ticket: 100, visits: 10, purchases: 4, agreed: 30000 });
  const p = paths(interview(f), estimate(f));
  assert.deepEqual([p.extra, p.conversion, p.requiredVisits, p.basket, p.daily], [60, 50, 150, 125, 1]);
  assert.throws(() => estimate(form({ duration: 90, days: 91, agreed: 100 })));
  assert.throws(() => estimate(form({ barrier: 'full', baseline: 100, agreed: 200 })));
});
test('automatic counter instructions stay private and idempotent across meetings', async () => {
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
      await recordMeeting(db, day, '', form({ failed: 'خصوصی' }));
      const first = await latest(db, day);
      assert.equal(await dispatch(db, day), false);
      assert.equal(await launch(db, day), null);
      await root("update public.store_interviews set started=now()-interval '2 hours' where seller_id=$1", [
        store,
      ]);
      await recordMeeting(
        db,
        day,
        first.id,
        form({
          auto: 'yes',
          duration: 90,
          days: 65,
          agreed: 50000,
          start: 'yes',
          failed: 'خصوصی',
          complement: 'جوراب',
        }),
      );
      const r = await road(db, day);
      assert.equal(r.f.session.meetings, 2);
      assert.equal(r.f.trial.left, 90);
      assert.equal(r.f.trial.businessLeft, 65);
      assert.equal(automatic(r), true);
      assert.equal(await dispatch(db, day), true);
      assert.equal(await dispatch(db, day), false);
      await expectSqlError(
        db,
        "insert into public.trade_checks(day,state) values($1,'none')",
        [day],
        '42501',
      );
      await login(staff);
      await db.query(
        "select exists(select from public.v_valid_invoices where seller_id=app.current_seller_id() and status='completed' and purchased_at>=app.day_start($1::date-1)) sales",
        [day],
      );
      assert.equal(await latest(db, day), null);
      const w = await currentWork(db, day);
      assert.match(w.instruction, /جوراب/);
      assert.doesNotMatch(w.instruction, /خصوصی/);
      await db.query("insert into public.trade_checks(day,state) values($1::date-1,'offline')", [day]);
      await login(agent);
      assert.equal((await latest(db, day)).state, 'offline');
    });
  } finally {
    await db.end();
  }
});
