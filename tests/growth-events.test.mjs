import { test } from 'node:test';
import assert from 'node:assert/strict';
import { client, asClaims, asRole, ownerOf } from './helpers.mjs';
import { countEvents } from '../src/modules/coaching/events.ts';
import { seedUuid } from '../scripts/seed.mjs';
test('automatic coaching measures only events since acceptance through the business deadline and inside the tenant', async () => {
  const db = client();
  await db.connect();
  const a = seedUuid('seller:negarin'),
    b = seedUuid('seller:arian');
  try {
    await asClaims(db, ownerOf(a), async () => {
      const p = { since: '2024-10-01T10:00:00+03:30', due: '2024-10-01' };
      const count = (counter) => countEvents(db, { ...p, counter });
      const before = await count('contacts'),
        addons = await count('addons');
      await asRole(db, 'none', async () => {
        for (const shop of [b, a]) {
          await db.query("SELECT set_config('request.jwt.claims',$1,true)",[JSON.stringify(ownerOf(shop))]);
          await db.query(
            `INSERT INTO public.call_logs(seller_id,customer_id,outcome,called_at,idempotency_key)
     SELECT $1,id,'no_answer',app.day_start('2024-10-01')+v*interval '1 hour','growth-test-'||gen_random_uuid()::text
     FROM (SELECT id FROM public.customers WHERE seller_id=$1 LIMIT 1) c CROSS JOIN unnest(ARRAY[9,10,23,24]) v`,
            [shop],
          );
        }
        await db.query(
          `INSERT INTO public.till_addons(seller_id,invoice_id,antecedent_product_id,product_id,accepted,created_at,idempotency_key)
     SELECT $1,i.id,p.id,p.id,false,app.day_start('2024-10-01')+interval '12 hours','growth-test-'||gen_random_uuid()::text
     FROM (SELECT id FROM public.invoices WHERE seller_id=$1 LIMIT 1) i CROSS JOIN (SELECT id FROM public.products WHERE seller_id=$1 LIMIT 1) p`,
          [a],
        );
      });
      assert.equal(await count('contacts'), before + 2);
      assert.equal(await count('addons'), addons + 1);
      assert.equal(await count('unknown'), 0);
      assert.equal(await countEvents(db, { ...p, counter: 'decisions', since: '2099-01-01' }), 0);
    });
  } finally {
    await db.end();
  }
});
