import test from 'node:test';
import assert from 'node:assert/strict';
import { client, asClaims, asRole, ownerOf, expectSqlError } from './helpers.mjs';
import { seedUuid } from '../scripts/seed.mjs';
import { termReview } from '../src/lib/term-review.mjs';
import { routeIssue, suggestions } from '../src/modules/support/audience.ts';
import { choices } from '../src/modules/support/options.ts';
test('operator only onboarding and scoped term totals', async () => {
  const db = client();
  await db.connect();
  const a = seedUuid('seller:negarin');
  try {
    await asClaims(db, ownerOf(a), async () => {
      await asRole(db, 'app_public_actions', () =>
        expectSqlError(
          db,
          'select public.local_password_signup(null,null,null,null,null,null,null)',
          [],
          '42501',
        ),
      );
      await expectSqlError(db, "select public.team_invite('09121112222','support')", [], '42501');
      await expectSqlError(
        db,
        "select public.team_invite_password('09121112222','support',null)",
        [],
        '42501',
      );
      await asRole(db, 'none', () =>
        db.query(
          "insert into public.subscriptions(seller_id,plan_key,trial_ends_at,term_periods) values($1,'standard',now(),array[tstzrange(now()-interval '2 days',now()+interval '1 day')]) on conflict(seller_id) do update set term_periods=excluded.term_periods",
          [a],
        ),
      );
      await db.query("insert into public.coach_reviews(kind,body) values('plan','{}')");
      const [r] = await termReview(db);
      assert.ok(+r.waiting >= 1);
      assert.equal(r.ended, false);
    });
  } finally {
    await db.end();
  }
});
test('recurring credit issue starts with a specific comparison and respects eligible customers', () => {
  const p = { industry: 'jewelry', model: 'mixed' };
  assert.ok(choices('fashion').barriers.includes('سایز نامناسب'));
  assert.equal(routeIssue('credit', '', [], p).group, 'prospect');
  assert.equal(routeIssue('credit', '', [{ inquiry: true }], p).group, 'inquiry');
  assert.equal(routeIssue('credit', '', [{ inquiry: true, late: true }], p).group, 'prospect');
  assert.match(suggestions(p, 'prospect', 'convert', 'credit', 'پیش‌پرداخت')[0], /وزن/);
});
