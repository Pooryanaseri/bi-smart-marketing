import { signature, quality } from '../src/modules/support/discovery.ts';
import { test } from 'node:test';
import assert from 'node:assert/strict';
import { interview } from '../src/modules/support/interview.ts';
import { client, asClaims, asRole } from './helpers.mjs';
import { randomUUID } from 'node:crypto';
import { recordMeeting } from '../src/modules/support/interview.ts';
import { dispatch, road, currentWork } from '../src/modules/support/road.ts';
test('guided drafts and conflicting or stale agreements cannot reach the counter', async () => {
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
      const fill = (o) => Object.entries(o).forEach(([k, v]) => form.set(k, v));
      fill({
        version: '95',
        depth: 'quick',
        intent: 'draft',
        channel: 'shop',
        model: 'repeat',
        barrier: 'unknown',
        budget: 'none',
      });
      const save = () => recordMeeting(db, day, '', form);
      async function pending() {
        const r = await road(db, day);
        assert.ok(!r.f.session);
        assert.ok(r.pendingDraft);
        form.set('draftId', r.pendingDraft.id);
        return quality(r.pendingDraft.answers);
      }
      assert.equal(await save(), false);
      await pending();
      fill({
        product: 'کفش',
        priority: 'return',
        barrier: 'basket',
        responsible: 'مالک',
        readiness: 'ready',
        resources: 'available',
        action: 'basket',
        aim: 'basket',
        concern: 'مشتری قدیمی برنمی‌گردد',
        outcome: 'ثبت موعد بعدی',
        test: 'اگر نپذیرفت روش را تغییر دهیم',
        reviewDays: 3,
        source: 'دفتر',
        intent: 'final',
        auto: 'yes',
        confirmed: 'yes',
      });
      form.set('seal', signature(form));
      assert.equal(await save(), false);
      assert.equal((await pending()).phase, 'check');
      fill({ action: 'booking', aim: 'return', barrier: 'return' });
      form.set('seal', signature(form));
      form.set('source', 'دفتر دوم');
      assert.equal(await save(), false);
      assert.equal((await pending()).phase, 'ready');
      assert.ok(!(await currentWork(db, day)));
      form.set('seal', signature(form));
      assert.equal(await save(), true);
      assert.ok(!(await road(db, day)).pendingDraft);
      await dispatch(db, day);
      assert.equal((await currentWork(db, day))?.task, 'booking');
      assert.ok((await db.query("select 1 from public.discovery_checks where phase='running'")).rowCount);
      await login(owner);
      assert.equal((await db.query('select * from public.discovery_checks')).rowCount, 0);
    });
  } finally {
    await db.end();
  }
});
test('hypotheses, resources, economic limits, branch scope and review evidence gate action', () => {
  const f = new FormData();
  for (const [k, v] of Object.entries({
    version: '95',
    model: 'repeat',
    channel: 'shop',
    budget: 'none',
    barrier: 'basket',
    product: 'کفش',
    priority: 'basket',
    aim: 'basket',
    action: 'basket',
    cause: 'mix',
    alternative: 'price',
    distinction: 'قیمت پذیرفته شد',
    proof: 'record',
    example: 'فاکتور تک قلمی',
    reason: 'مکمل معرفی نشد',
    resources: 'available',
    readiness: 'ready',
    responsible: 'مالک',
    source: 'صندوق',
    test: 'اگر نپذیرفت روش را تغییر دهیم',
    reviewDays: 5,
    confirmed: 'yes',
    concern: 'مبلغ کم فاکتور',
    outcome: 'خرید اقلام مکمل',
  }))
    f.set(k, v);
  const a = interview(f);
  assert.equal(quality(a).score, 100);
  for (const patch of [
    { alternative: 'mix' },
    { economy: 'cash' },
    { proof: 'guess' },
    { resources: 'blocked' },
    { branchScope: 'جم' },
    { reviewRequired: true },
    { historyBad: 'basket' },
  ])
    assert.equal(quality({ ...a, ...patch }).phase, 'check');
  assert.equal(quality({ ...a, branchScope: 'جم', comparison: 'هفته قبل' }).phase, 'completed');
  assert.equal(
    quality({
      ...a,
      priority: 'unknown',
      reported: 'unknown',
      aim: 'unknown',
      action: 'capture',
      cause: 'unknown',
      proof: 'guess',
      alternative: 'unknown',
      model: 'unknown',
    }).phase,
    'completed',
  );
});
