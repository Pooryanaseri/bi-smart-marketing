import { test } from 'node:test';
import assert from 'node:assert/strict';
import { client, asClaims, asRole, ownerOf, tenant, expectSqlError } from './helpers.mjs';
import { seedUuid } from '../scripts/seed.mjs';
test('Owner approval, isolated JPEG, single claim, stale price and cancellation', async () => {
  const db = client(),
    s = seedUuid('seller:negarin');
  await db.connect();
  try {
    await asClaims(db, ownerOf(s), async () => {
      const sql = `INSERT INTO public.studio_queue(product_id,product_name,price,channel,destination,caption,picture,nonce,due)
 SELECT p.id,p.name,p.sale_price+$1::numeric,'instagram','123456','post',repeat('x',100)::bytea,gen_random_uuid(),now()
 FROM public.products p WHERE p.is_active AND (SELECT sum(quantity) FROM public.inventory_events WHERE product_id=p.id)>0 LIMIT 1 RETURNING id`;
      const insert = async (n = 0) => (await db.query(sql, [n])).rows[0].id;
      const take = () =>
        asRole(db, 'app_worker', async () => (await db.query('SELECT public.job_studio_take() q')).rows[0].q);
      const image = () =>
        asRole(
          db,
          'app_public_actions',
          async () => (await db.query('SELECT picture FROM public.studio_queue')).rowCount,
        );
      await db.query('RESET ROLE');
      await db.query(
        'INSERT INTO public.messaging_settings(seller_id,messaging_enabled) VALUES($1,true) ON CONFLICT(seller_id) DO UPDATE SET messaging_enabled=true',
        [s],
      );
      await db.query('SET LOCAL ROLE authenticated');
      await expectSqlError(db, 'SELECT public.job_studio_take()', [], '42501');
      const id = await insert();
      const claims = (c) => db.query("SELECT set_config('request.jwt.claims',$1,true)", [JSON.stringify(c)]);
      for (const c of [tenant(s), ownerOf(seedUuid('seller:arian'))]) {
        await claims(c);
        assert.equal((await db.query('SELECT id FROM public.studio_queue WHERE id=$1', [id])).rowCount, 0);
      }
      await claims(ownerOf(s));
      const q = await take();
      assert.equal(q.id, id);
      assert.equal(await take(), null);
      assert.equal(await image(), 0);
      await db.query("SELECT set_config('app.studio_media',$1,true)", [q.key]);
      assert.equal(await image(), 1);
      await asRole(db, 'app_worker', () => db.query("SELECT public.job_studio_done($1,'sent','123')", [id]));
      assert.equal(await image(), 0);
      await insert(1);
      assert.equal((await take()).blocked, true);
      const cancel = await insert();
      await db.query("UPDATE public.studio_queue SET state='cancelled',picture=NULL WHERE id=$1", [cancel]);
      assert.equal(await take(), null);
    });
  } finally {
    await db.end();
  }
});
