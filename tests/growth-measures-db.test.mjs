import test from 'node:test';
import assert from 'node:assert/strict';
import { client, asClaims, ownerOf } from './helpers.mjs';
import { seedUuid } from '../scripts/seed.mjs';
import { countEvents, windowFacts, planCampaigns } from '../src/modules/coaching/events.ts';
import { counters } from '../src/lib/growth-guidance.ts';

test('closed week agrees with valid invoices, all counters respect cutoffs, campaign selection stays within the plan and shop', async () => {
  const db = client();
  await db.connect();
  const a = seedUuid('seller:negarin'),
    b = seedUuid('seller:arian');
  const plan = { since: '2025-01-01', due: '2026-10-10' };
  const end = '2026-10-01';
  try {
    let id;
    await asClaims(db, ownerOf(a), async () => {
      const week = await windowFacts(db, end);
      const expected = (
        await db.query(
          "SELECT count(*)::int n,sum(subtotal-discount_amount)::float8 goods FROM public.v_valid_invoices WHERE status='completed' AND purchased_at>=app.day_start('2026-09-25') AND purchased_at<app.day_start('2026-10-02')",
        )
      ).rows[0];
      assert.ok(expected.n > 0);
      assert.equal(typeof week.recorded, 'boolean');
      assert.equal(week.orders, expected.n);
      assert.equal(week.goods, expected.goods);
      for (const counter of Object.keys(counters))
        assert.equal(await countEvents(db, { ...plan, counter, since: '2099-01-01' }), 0);
      const rows = await planCampaigns(db, plan, '2026-10-10');
      assert.deepEqual(await planCampaigns(db, {}, end), []);
      assert.deepEqual(await planCampaigns(db, { ...plan, since: '2099-01-01' }, end), []);
      if (rows.length) {
        id = rows[0].id;
        assert.deepEqual(await planCampaigns(db, plan, '2026-10-10', id), [rows[0]]);
        assert.deepEqual(await planCampaigns(db, plan, '2024-01-01', id), []);
      }
    });
    if (id)
      await asClaims(db, ownerOf(b), async () =>
        assert.deepEqual(await planCampaigns(db, plan, '2026-10-10', id), []),
      );
  } finally {
    await db.end();
  }
});
