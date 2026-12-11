import { before, after, test } from 'node:test';
import { randomUUID } from 'node:crypto';
import assert from 'node:assert/strict';
import { seedUuid } from '../scripts/seed.mjs';
import { asClaims, asRole, client, expectSqlError, ownerOf } from './helpers.mjs';

const seller = seedUuid('seller:negarin');
let db;
before(async () => { db=client(); await db.connect(); });
after(()=>db.end());

test('an owner-approved birthday choice is locked per customer and season', async () => {
  await asClaims(db,ownerOf(seller), async () => {
    await asRole(db,'none',async () => {
      await db.query('UPDATE public.messaging_settings SET max_discount_pct=20 WHERE seller_id=$1',[seller]);
    });
    await db.query("SELECT public.save_birthday_plan(true,10,7,'[]')");
    const {rows:[customer]}=await db.query(`SELECT c.id,c.phone_norm FROM public.customers c WHERE c.phone_norm IS NOT NULL AND c.consent_sms
      AND c.erased_at IS NULL AND NOT c.archived_for_marketing LIMIT 1`);
    const {rows:[letter]}=await asRole(db,'none',()=>db.query(`INSERT INTO app.birthday_letters
      (seller_id,customer_id,phone_norm,season,valid_until,send_until,pct,packages,attempts)
      VALUES($1,$2,$3,1405,now()+interval '7 days',now()+interval '1 day',10,'[]',1) RETURNING token`,[seller,customer.id,customer.phone_norm]));
    await asRole(db,'app_public_actions', async () => {
      const choose=async n=>(await db.query('SELECT public.birthday_link($1,NULL,NULL,$2) AS b',[letter.token,n])).rows[0].b;
      assert.equal((await choose(1)).choice,null);
      assert.equal((await choose(0)).choice,0);
      assert.equal((await choose(1)).choice,0);
    });
    const offer=(await db.query('SELECT public.till_birthday($1) AS b',[customer.phone_norm])).rows[0].b;
    assert.equal(offer.token,letter.token);
    assert.equal(offer.pct,10);
    const {rows:[pr]}=await db.query('SELECT id FROM public.products WHERE is_active ORDER BY sku LIMIT 1');
    const payload={idempotency_key:randomUUID(),phone:customer.phone_norm,items:[{product_id:pr.id,quantity:1,unit_price:1000}]};
    const redeem=async ()=>(await db.query('SELECT public.birthday_sale($1,$2) AS r',[JSON.stringify(payload),letter.token])).rows[0].r;
    const invoice=await redeem();
    assert.equal(Number(invoice.total),900-Number(invoice.vip_discount||0));
    assert.equal((await redeem()).invoice_id,invoice.invoice_id);
    payload.idempotency_key=randomUUID();
    await expectSqlError(db,'SELECT public.birthday_sale($1,$2)',[JSON.stringify(payload),letter.token],'P0001');
  });
});
