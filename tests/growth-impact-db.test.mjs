import { test } from 'node:test';
import assert from 'node:assert/strict';
import { client, asClaims, asRole, ownerOf } from './helpers.mjs';
import { diagnosticWeeks } from '../src/modules/coaching/diagnostic-data.ts';
import { impactDays, measureImpact } from '../src/modules/coaching/impact-data.ts';
import { linkedOrders } from '../src/modules/coaching/target-data.ts';
import { seedUuid } from '../scripts/seed.mjs';
test('owner evidence: isolated completed dates, accepted contacts and no cross-invoice double counting', async () => {
  const db = client();
  await db.connect();
  const a = seedUuid('seller:negarin'),
    b = seedUuid('seller:arian');
  try {
    await asClaims(db, ownerOf(a), async () => {
      const end = '2026-10-01',
        start = '2026-09-01';
      const [week, prior] = await diagnosticWeeks(db, end);
      // Independent, single-window checks guard order, boundaries and incomplete-week exclusion.
      const expected = [];
      for (let k = 2; k <= 5; k++) {
        const { rows } = await db.query(`
          SELECT sum(subtotal-discount_amount)::float8 amount
          FROM public.v_valid_invoices
          WHERE status='completed' AND purchased_at>=app.day_start($1::date-$2::int-7)
            AND purchased_at<app.day_start($1::date-$2::int)
          HAVING count(*)>=5 AND count(distinct (purchased_at AT TIME ZONE app.business_tz())::date)>=3
            AND (app.recording_check($1::date-$2::int-7,$1::date-$2::int-1)->>'complete')::boolean`,
          [end, 7*k]);
        if (rows.length) expected.push(rows[0].amount);
      }
      assert.deepEqual(week.reference, expected);
      assert.equal(prior.reference, null);
      const days = await impactDays(db, '2026-09-17', '2026-09-30', 'contacts');
      assert.equal(days.length, 14);
      assert.equal(
        week.orders,
        days.slice(7).reduce((n, r) => n + r.orders, 0),
      );
      assert.equal(
        prior.orders,
        days.slice(0, 7).reduce((n, r) => n + r.orders, 0),
      );
      assert.equal((await measureImpact(db, { started: end, due: end }, '2026-09-30')).status, 'pending');
      const read = () => linkedOrders(db, start + 'T00:00:00+03:30', end);
      const before = await read();
      await asRole(db, 'none', async () => {
        for (const shop of [b, a]) {
          await db.query("SELECT set_config('request.jwt.claims',$1,true)", [JSON.stringify(ownerOf(shop))]);
          await db.query(
            `INSERT INTO public.call_logs(seller_id,customer_id,outcome,called_at,idempotency_key)
 SELECT $1,id,'no_answer',app.day_start($2::date)+interval '9 hours','impact-'||gen_random_uuid()::text
 FROM public.customers WHERE seller_id=$1 LIMIT 1`,
            [shop, end],
          );
        }
      });
      const after = await read();
      const contact = (rows) => rows.find((r) => r.key === 'contacts');
      assert.equal(contact(after).n, contact(before).n + 1);
      assert.equal(contact(after).wins, contact(before).wins);
      assert.equal(contact(after).sales, contact(before).sales);
      assert.equal(
        (await impactDays(db, end, end, 'contacts'))[0].events,
        (
          await db.query(
            'SELECT count(*)::int n FROM public.call_logs WHERE called_at>=app.day_start($1::date) AND called_at<app.day_start($1::date+1)',
            [end],
          )
        ).rows[0].n,
      );
    });
  } finally {
    await db.end();
  }
});
