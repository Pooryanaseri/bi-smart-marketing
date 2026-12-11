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
    const {rows:[pr]}=await db.query('SELECT id FROM public.products WHERE is_active ORDER BY sku LIMIT 1');
    const phone='09129998886';
    const {rows:[purchase]}=await db.query('SELECT public.quick_sale($1) AS r',[JSON.stringify({
      phone,name:'آزمون کد تولد',consent_sms:true,idempotency_key:randomUUID(),
      items:[{product_id:pr.id,quantity:1,unit_price:1000}]
    })]);
    const customer=(await db.query('SELECT id,phone_norm FROM public.customers WHERE id=$1',[purchase.r.customer_id])).rows[0];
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
    const payload={idempotency_key:randomUUID(),phone:customer.phone_norm,items:[{product_id:pr.id,quantity:1,unit_price:1000}]};
    const redeem=async ()=>(await db.query('SELECT public.birthday_sale($1,$2) AS r',[JSON.stringify(payload),letter.token])).rows[0].r;
    const invoice=await redeem();
    assert.equal(Number(invoice.total),900-Number(invoice.vip_discount||0));
    assert.equal((await redeem()).invoice_id,invoice.invoice_id);
    payload.idempotency_key=randomUUID();
    await expectSqlError(db,'SELECT public.birthday_sale($1,$2)',[JSON.stringify(payload),letter.token],'P0001');
  });
});

test('a later invitation collects a Persian month and day and issues one annual package', async () => {
  await asClaims(db,ownerOf(seller), async () => {
    const one=async (sql,args)=>(await db.query(sql,args)).rows[0];
    const {id:product}=await one("SELECT public.quick_product('بسته تست تولد',10000,5000,10,$1) AS id",[randomUUID()]);
    const {customer_id:customer}= (await one('SELECT public.quick_sale($1) AS r',[JSON.stringify({
      phone:'09129998887',name:'آزمون تولد',consent_sms:true,idempotency_key:randomUUID(),
      items:[{product_id:product,quantity:1,unit_price:10000}]
    })])).r;
    await asRole(db,'none',()=>db.query("UPDATE public.messaging_settings SET max_discount_pct=20,messaging_enabled=true,quiet_hours_start='22:00',quiet_hours_end='08:00' WHERE seller_id=$1",[seller]));
    await db.query('SELECT public.save_birthday_plan(true,10,7,$1)',[JSON.stringify([[product]])]);
    const queue=()=>asRole(db,'app_worker',()=>db.query(`SELECT public.queue_birthday_letters(
      (now() AT TIME ZONE 'Asia/Tehran')::date+1,1405,815,false,'{}')`));
    const claim=async()=>asRole(db,'app_worker',()=>db.query(`SELECT * FROM public.claim_birthday_letters(
      (((now() AT TIME ZONE 'Asia/Tehran')::date+1)+time '12:00') AT TIME ZONE 'Asia/Tehran',500)`));
    const ourLetter=season=>asRole(db,'none',()=>one('SELECT token,attempts FROM app.birthday_letters WHERE customer_id=$1 AND season=$2',[customer,season]));
    await queue();
    await claim();
    const invitation=await ourLetter(0);
    assert.ok(invitation.attempts);
    await asRole(db,'app_public_actions',async()=>{
      assert.equal((await one('SELECT public.birthday_link($1,8,31,NULL) AS b',[invitation.token])).b.saved,false);
      assert.equal((await one('SELECT public.birthday_link($1,8,15,NULL) AS b',[invitation.token])).b.saved,true);
    });
    await queue();
    await queue();
    await claim();
    const gift=await ourLetter(1405);
    assert.ok(gift.attempts);
    const chosen=await asRole(db,'app_public_actions',()=>one('SELECT public.birthday_link($1,NULL,NULL,1) AS b',[gift.token]));
    assert.equal(chosen.b.packages[0][0].id,product);
    const payload={phone:'09129998887',idempotency_key:randomUUID(),items:[{product_id:product,quantity:2,unit_price:10000}]};
    const sale=await one('SELECT public.birthday_sale($1,$2) AS r',[JSON.stringify(payload),gift.token]);
    assert.equal(Number(sale.r.total),19000,'one package, one unit discounted');
  });
});
