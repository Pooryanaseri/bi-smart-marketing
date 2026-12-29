import { provisionCoach } from './helpers.mjs';
import { test } from 'node:test';
import assert from 'node:assert/strict';
import { client, asClaims, asRole, ownerOf, expectSqlError } from './helpers.mjs';
import { seedUuid } from '../scripts/seed.mjs';
import { groups, goals, recommend } from '../src/modules/support/audience.ts';
import { guides, industryKey, guideFor } from '../src/modules/support/industry-guides.ts';
import { KITS } from '../src/lib/industry-kits.mjs';

test('all supported industries: distinct acquisition and comparison, all audiences and goals, protected debt', () => {
  const first = new Set();
  for (const industry of Object.keys(guides)) {
    const p = { industry, model: 'credit', channels: 'social' };
    assert.equal(industryKey(KITS[industry].label), industry);
    first.add(recommend(p, 'prospect', 'reach').action);
    assert.notEqual(recommend(p, 'inquiry', 'convert').action, recommend(p, 'prospect', 'reach').action);
    for (const g of Object.keys(groups))
      for (const goal of Object.keys(goals)) {
        if (goal === 'collect' && g !== 'late') continue;
        const r = recommend(p, g, goal);
        assert.ok(r.action && r.metric && !r.action.includes('undefined') && r.action.length <= 1000);
        if (g === 'late') {
          assert.match(r.action, /وصول/);
          assert.doesNotMatch(r.action, /پیش‌پرداخت/);
          assert.equal(r.guidance, null);
        } else assert.ok(r.guidance.measure && r.guidance.probe && r.guidance.guard);
      }
    assert.match(recommend({ ...p, noContact: true }, 'VIP', 'retain').action, /بدون تماس/);
  }
  assert.equal(first.size, 12);
  assert.equal(guideFor('books'), null);
  assert.equal(industryKey('طلافروشي'), 'jewelry');
  assert.equal(industryKey('فروشگاه موبايل'), 'mobile');
  assert.equal(industryKey('آرایشگاه'), 'salon');
  assert.equal(industryKey('پوشاک کودک'), 'kids');
});
test('every subscription needs a live coach, including old and trial plans with no coach assigned', async () => {
  const db = client();
  await db.connect();
  const A = seedUuid('seller:negarin');
  const q = async (sql, v = []) => (await db.query(sql, v)).rows[0];
  try {
    await asClaims(db, ownerOf(A), async () => {
      const { id } = await q("insert into public.coach_reviews(kind,body) values ('plan',$1) returning id", [
        { cost: '0', risk: 'observe' },
      ]);
      const all = await asRole(
        db,
        'none',
        async () => (await db.query('select key,support from public.billing_plans')).rows,
      );
      assert.ok(all.length >= 3);
      for (const plan of all) {
        assert.notEqual(plan.support, 'monitor');
        await asRole(db, 'none', () =>
          q(
            "insert into public.subscriptions(seller_id,plan_key,trial_ends_at) values($1,$2,now()+interval '10 days') on conflict(seller_id) do update set plan_key=excluded.plan_key",
            [A, plan.key],
          ),
        );
        assert.equal((await q('select app.review_authority() who')).who, 'support');
        await expectSqlError(db, "update public.coach_reviews set state='ready' where id=$1", [id], '42501');
      }
      await asRole(db, 'none', () =>
        q("update public.subscriptions set plan_key='base' where seller_id=$1", [A]),
      );
      const sub = await provisionCoach(db,'09120000987');
      await q('select public.team_set_support_data($1,true)', [sub]);
      const who = (c) => q("select set_config('request.jwt.claims',$1,true)", [JSON.stringify(c)]);
      const undecided=await q("insert into public.coach_reviews(kind,body) values('plan',$1) returning id",[{costUnknown:true,cost:'0',risk:'observe'}]);
      await who({ ...ownerOf(A), seller_role: 'support', sub });
      await expectSqlError(db,"update public.coach_reviews set state='ready' where id=$1",[undecided.id],'23514');
      assert.equal(
        (await q("update public.coach_reviews set state='ready' where id=$1 returning authority", [id]))
          .authority,
        'support',
      );
      await who(ownerOf(A));
      await q('select public.team_set_support_data($1,false)', [sub]);
      assert.equal(
        (await q('select app.review_live(reviewer,authority) ok from public.coach_reviews where id=$1', [id]))
          .ok,
        false,
      );
    });
  } finally {
    await db.end();
  }
});
