import test from 'node:test';
import assert from 'node:assert/strict';
import { seedUuid } from '../scripts/seed.mjs';
import { asClaims, asRole, client, ownerOf } from './helpers.mjs';

test('owner approval uses current channel consent and current stock; rejection remains possible', async () => {
  const db = client();
  await db.connect();
  const seller = seedUuid('seller:negarin');
  try {
    await asClaims(db, ownerOf(seller), async () => {
      const admin = fn => asRole(db,'none',fn);
      const customer = (await db.query('SELECT id FROM public.customers WHERE marketing_consent AND consent_sms AND consent_email AND NOT archived_for_marketing ORDER BY id LIMIT 1')).rows[0].id;
      const product = (await db.query('SELECT id FROM public.products WHERE is_active LIMIT 1')).rows[0].id;
      const offer = async channel => (await admin(() => db.query(`
        INSERT INTO public.smart_suggestions (seller_id,customer_id,product_id,engine,suggestion_type,title,description,reason_code,
          reason_metadata_json,confidence_score,risk_level,recommended_channel,recommended_tone,recommended_incentive,
          status,idempotency_key,expires_at)
        VALUES ($1,$2,$3,'recommender','cross_sell','t','d','related','{}',0.8,'medium',$4,'neutral','none',
          'pending_approval','recheck-'||$4,now()+interval '1 day') RETURNING id`,[seller,customer,product,channel]))).rows[0].id;
      const decide = async (id, approve) => (await db.query('SELECT public.decide_suggestion($1,$2,$3) AS result',
        [id,approve,approve ? null : 'تغییر شرایط'])).rows[0].result;
      const sms = await offer('sms'), email = await offer('email');
      await admin(() => db.query('UPDATE public.customers SET consent_sms=false WHERE id=$1',[customer]));
      assert.deepEqual(await decide(sms,true),{decided:false,reason:'contact_unavailable'});
      assert.equal((await decide(sms,false)).status,'rejected');
      await admin(() => db.query(`INSERT INTO public.inventory_events (seller_id,product_id,event_type,quantity,occurred_at)
        SELECT $1,$2,'adjustment',-sum(quantity),now() FROM public.inventory_events WHERE seller_id=$1 AND product_id=$2
        HAVING sum(quantity)<>0`,[seller,product]));
      assert.deepEqual(await decide(email,true),{decided:false,reason:'product_unavailable'});
      await admin(() => db.query("INSERT INTO public.inventory_events (seller_id,product_id,event_type,quantity,occurred_at) VALUES ($1,$2,'receipt',1,now())",[seller,product]));
      assert.equal((await decide(email,true)).status,'approved');
      assert.equal((await decide(email,true)).reason,'not_pending');
    });
  } finally { await db.end(); }
});
