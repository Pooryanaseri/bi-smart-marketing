import { test } from 'node:test';
import assert from 'node:assert/strict';
import { client, asClaims, asRole, ownerOf } from './helpers.mjs';
import { activity, channels } from '../src/modules/coaching/target-data.ts';
import { seedUuid } from '../scripts/seed.mjs';
test('goal activity respects business dates, current-day attempts and store isolation', async () => {
  const db = client();
  await db.connect();
  const a = seedUuid('seller:negarin'),
    b = seedUuid('seller:arian');
  try {
    await asClaims(db, ownerOf(a), async () => {
      const date = '2026-10-01',
        stats = await activity(db, date);
      const expected = await db.query(
        "SELECT coalesce(sum(subtotal-discount_amount),0)::float8 goods FROM public.v_valid_invoices WHERE status='completed' AND purchased_at>=app.day_start($1::date-7) AND purchased_at<app.day_start($1::date)",
        [date],
      );
      assert.equal(stats.recent, expected.rows[0].goods);
      const read = async () => (await channels(db, date)).find((v) => v.key === 'contacts');
      const old = await read();
      await asRole(db, 'none', async () => {
        for (const shop of [b, a]) {
          await db.query("SELECT set_config('request.jwt.claims',$1,true)", [JSON.stringify(ownerOf(shop))]);
          await db.query(
            `INSERT INTO public.call_logs(seller_id,customer_id,outcome,called_at,idempotency_key)
 SELECT $1,id,'no_answer',app.day_start($2::date)+v*interval '1 hour','growth-test-'||gen_random_uuid()::text
 FROM (SELECT id FROM public.customers WHERE seller_id=$1 LIMIT 1) c CROSS JOIN unnest(ARRAY[-1,0,23,24]) v`,
            [shop, date],
          );
        }
      });
      const next = await read();
      assert.equal(next.attempts, old.attempts + 1);
      assert.equal(next.today, old.today + 2);
      assert.equal(next.wins, old.wins);
      assert.equal(next.goods, old.goods);
    });
  } finally {
    await db.end();
  }
});
