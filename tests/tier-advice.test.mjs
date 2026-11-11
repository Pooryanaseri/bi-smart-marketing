// The recommended tier on «اشتراک»: from what the store needs help with (the owner's time, missing purchase prices,
// customers out of reach, goal tools left unused), never from what it can pay; every reason with its number.
import { after, before, test } from 'node:test';
import assert from 'node:assert/strict';
import { seedUuid } from '../scripts/seed.mjs';
import { recommendTier } from '../src/lib/billing.mjs';
import { tierSignals } from '../src/modules/billing/index.ts';
import { asClaims, client, ownerOf } from './helpers.mjs';

const ok = { minutes: 60, sold: 40, noCost: 0, customers: 200, reachable: 150, unusedTools: 1, members: 1, band: 'small' };

test('no need → base; one need → support; a large store or a team of 4+ with two needs → premium', () => {
  assert.equal(recommendTier(ok).tier, 'base');
  assert.match(recommendTier(ok).why[0], /«پایه» کافی است/);
  const time = recommendTier({ ...ok, minutes: 15 });
  assert.deepEqual([time.tier, time.needs], ['support', ['time']]);
  assert.match(time.why[0], /۱۵ دقیقه/);
  assert.deepEqual(recommendTier({ ...ok, noCost: 10 }).needs, ['cost']);             // 25% of 40
  assert.deepEqual(recommendTier({ ...ok, noCost: 8 }).needs, []);                    // 20%: not over
  assert.deepEqual(recommendTier({ ...ok, reachable: 90 }).needs, ['reach']);
  assert.deepEqual(recommendTier({ ...ok, unusedTools: 3 }).needs, ['tools']);
  assert.equal(recommendTier({ ...ok, minutes: 15, unusedTools: 4 }).tier, 'support');                  // small store, two needs
  assert.equal(recommendTier({ ...ok, minutes: 15, unusedTools: 4, band: 'large' }).tier, 'premium');
  assert.equal(recommendTier({ ...ok, minutes: 15, unusedTools: 4, members: 4 }).tier, 'premium');
  assert.equal(recommendTier({ ...ok, minutes: 15, band: 'large' }).tier, 'support');                    // one need: not premium
  assert.equal(recommendTier({ ...ok, band: 'large', members: 9 }).tier, 'base');                        // big but needs nothing: no upsell
});

test('unknown signals count for nothing; small samples do not trigger a need', () => {
  const r = recommendTier({ ...ok, minutes: null, unusedTools: null, sold: 3, noCost: 3, customers: 10, reachable: 0 });
  assert.equal(r.tier, 'base');
  assert.ok(r.why.some((t) => /هدف سود/.test(t) && /ننوشته‌اید/.test(t)));
});

let db;
before(async () => { db = client(); await db.connect(); });
after(() => db.end());

test('the signals are the owner\'s own store\'s, read under RLS', async () => {
  const A = seedUuid('seller:negarin');
  await asClaims(db, ownerOf(A), async () => {
    const s = await tierSignals(db, 'small');
    const want = (await db.query(`SELECT (SELECT count(*) FROM public.customers WHERE erased_at IS NULL)::int AS c,
      (SELECT count(*) FROM public.seller_members WHERE status = 'active')::int AS m`)).rows[0];
    assert.deepEqual([s.customers, s.members, s.band], [want.c, want.m, 'small']);
    assert.ok(s.reachable <= s.customers && s.noCost <= s.sold);
    const other = (await db.query('SELECT count(*)::int AS n FROM public.customers WHERE seller_id <> $1', [A])).rows[0].n;
    assert.equal(other, 0, 'RLS: no other store\'s customers');
    assert.ok(['base', 'support', 'premium'].includes(recommendTier(s).tier));
  });
});
