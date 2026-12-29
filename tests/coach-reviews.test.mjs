import { provisionCoach } from './helpers.mjs';
import test from 'node:test';
import assert from 'node:assert/strict';
import { seedUuid } from '../scripts/seed.mjs';
import { client, asClaims, asRole, ownerOf, expectSqlError } from './helpers.mjs';
import { eligible, recommend, validPlan } from '../src/modules/support/audience.ts';
const A = seedUuid('seller:negarin');
const B = seedUuid('seller:arian');
test('industry, goal, credit risk and consent shape the same audience', () => {
  const profile = { industry: 'jewelry', model: 'credit' };
  assert.match(recommend(profile, 'inquiry', 'convert').action, /اجرت/);
  assert.match(recommend({ ...profile, industry: 'fashion' }, 'inquiry', 'convert').action, /سایز/);
  assert.match(recommend({ ...profile, industry: 'پوشاک' }, 'inquiry', 'convert').action, /سایز/);
  assert.match(recommend(profile, 'late', 'reach').action, /وصول/);
  const good = { segment: 'VIP', inquiry: true, contact: true };
  const list = [good, { ...good, late: true }, { ...good, creditBlocked: true }, { ...good, contact: false }];
  assert.deepEqual(eligible(list, 'VIP', 'contact', true), [good]);
  assert.deepEqual(eligible(list, 'late', 'observe', true), [list[1]]);
  assert.equal(eligible(list, 'inquiry', 'observe', false).length, 3);
  const b = {
    action: 'a',
    metric: 'm',
    person: 'p',
    issue: 'i',
    start: '2026-12-01',
    end: '2026-12-30',
    mode: 'period',
    cap: 10,
    cost: '0',
    risk: 'observe',
    group: 'VIP',
  };
  assert.ok(validPlan(b, profile));
  for (const x of [{ end: '2026-12-31' }, { cost: '1' }, { risk: 'price' }, { risk: 'contact' }, { cap: 0 }])
    assert.equal(validPlan({ ...b, ...x }, profile), false);
});
test('coach gate is enforced on existing campaigns and new plans, including change and revocation', async () => {
  const db = client();
  await db.connect();
  const q = async (sql, v = []) => (await db.query(sql, v)).rows[0];
  const set = (c) => q("select set_config('request.jwt.claims',$1,true)", [JSON.stringify(c)]);
  try {
    await asClaims(db, ownerOf(A), async () => {
      const sub = await provisionCoach(db,'09120000981');
      await q('select public.team_set_support_data($1,true)', [sub]);
      const coach = { ...ownerOf(A), sub, seller_role: 'support' };
      await asRole(db, 'none', () =>
        q(
          "insert into public.subscriptions(seller_id,plan_key,trial_ends_at) values($1,'support',now()+interval '30 days') on conflict(seller_id) do update set plan_key='support'",
          [A],
        ),
      );
      assert.equal((await q('select app.review_authority() a')).a, 'support');
      const id = (
        await q("insert into public.coach_reviews(kind,body) values('plan',$1) returning id", [
          { cost: '100', risk: 'spend' },
        ])
      ).id;
      const update = 'update public.coach_reviews set state=$2 where id=$1';
      await expectSqlError(db, update, [id, 'ready'], '42501');
      const campaign = (
        await q(
          "insert into public.campaigns(name,objective,audience,message,channel,incentive_type) values('آزمون','winback',$1,'یک هدیه کوچک برای خرید بعدی شما کنار گذاشته‌ایم.','sms','gift') returning id",
          [{ segments: ['At Risk', 'Churned'] }],
        )
      ).id;
      await asRole(db, 'app_worker', () => q("select app.submit_campaign_at($1, '2026-10-01')", [campaign]));
      await expectSqlError(db, "select public.decide_campaign($1,true,'ثبت')", [campaign], '42501');
      await set(coach);
      await q(update, [id, 'consent']);
      await expectSqlError(db, update, [id, 'ready'], '42501');
      await q(
        "insert into public.coach_reviews(kind,id,body) select 'campaigns',id,jsonb_build_object('terms',app.review_terms(to_jsonb(c))) from public.campaigns c where id=$1",
        [campaign],
      );
      await q(update, [campaign, 'ready']);
      await set(ownerOf(B));
      assert.equal(await q('select id from public.coach_reviews where id=$1', [id]), undefined);
      await set(ownerOf(A));
      await q(update, [id, 'ready']);
      assert.equal(
        (await q("select public.decide_campaign($1,true,'ثبت') r", [campaign])).r.status,
        'approved',
      );
      await asRole(db, 'app_worker', () =>
        q("select app.dispatch_campaign_at($1,'2026-10-01T07:00:00Z')", [campaign]),
      );
      await q(update, [id, 'pending']);
      assert.equal((await q('select reviewer from public.coach_reviews where id=$1', [id])).reviewer, null);
      await q('select public.team_set_support_data($1,false)', [sub]);
      assert.equal((await q("select app.review_live($1,'support') ok", [sub])).ok, false);
    });
  } finally {
    await db.end();
  }
});
