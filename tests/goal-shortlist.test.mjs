import test from 'node:test';
import assert from 'node:assert/strict';
import { seedUuid } from '../scripts/seed.mjs';
import { client, asClaims, asRole, ownerOf } from './helpers.mjs';
import { choosePortfolio } from '../src/lib/goal-portfolio.mjs';
import { getDecisionInputs } from '../src/modules/goals/decision-review.ts';

test('ineligible high-revenue offers cannot crowd affordable, profitable offers out of the shortlist', async () => {
  const db = client();
  await db.connect();
  const seller = seedUuid('seller:negarin');
  try {
    await asClaims(db,ownerOf(seller),async () => {
      await asRole(db,'none',async () => {
        await db.query("UPDATE public.smart_suggestions SET expires_at=now() WHERE seller_id=$1 AND status='pending_approval'",[seller]);
        await db.query('UPDATE public.messaging_settings SET messaging_enabled=true, monthly_marketing_budget=NULL, global_holdout_pct=0 WHERE seller_id=$1',[seller]);
        const { rows:[customer] } = await db.query('SELECT id FROM public.customers WHERE seller_id=$1 AND consent_sms AND consent_email AND phone IS NOT NULL AND sms_undeliverable_at IS NULL AND NOT archived_for_marketing LIMIT 1',[seller]);
        await db.query(`INSERT INTO public.smart_suggestions
          (seller_id,customer_id,engine,suggestion_type,title,description,reason_code,reason_metadata_json,confidence_score,
           expected_revenue,expected_cost,expected_net_profit,risk_level,recommended_channel,recommended_tone,recommended_incentive,
           status,idempotency_key,expires_at)
          SELECT $1,$2,'customer','winback','review-'||i,'d','segment_at_risk','{}',0.5,
            CASE WHEN i=25 THEN 400 ELSE 1000 END, CASE WHEN i<=12 THEN 101 ELSE 100 END,
            CASE WHEN i<=12 THEN 300 WHEN i<=24 THEN 1 ELSE 80 END,
            'low','sms','empathetic','none','pending_approval','goal-shortlist-'||i,now()+interval '1 day'
          FROM generate_series(1,25) AS i`,[seller,customer.id]);
      });
      const unrestricted = await getDecisionInputs(db,1000);
      assert.equal(unrestricted.offers.length,12);
      assert.ok(unrestricted.offers.every(o=>o.title!=='review-25'));
      const filtered = await getDecisionInputs(db,1000,100,20);
      assert.deepEqual(filtered.offers.map(o=>o.title),['review-25']);
      assert.deepEqual((await getDecisionInputs(db,1000,99,20)).offers,[]);
      // Move the low-ranked option to a second consenting customer. With the
      // original top 12 all aimed at one person only one action was selectable.
      await asRole(db,'none',async () => {
        await db.query(`UPDATE public.smart_suggestions s SET customer_id=(
          SELECT c.id FROM public.customers c WHERE c.seller_id=s.seller_id AND c.consent_sms
            AND c.phone IS NOT NULL AND c.sms_undeliverable_at IS NULL AND NOT c.archived_for_marketing AND c.id<>s.customer_id ORDER BY c.id LIMIT 1
        ) WHERE s.seller_id=$1 AND s.idempotency_key='goal-shortlist-25'`,[seller]);
      });
      const expanded = await getDecisionInputs(db,1400);
      assert.equal(expanded.offers.length,13);
      const two = choosePortfolio(expanded.offers,{gap:1400,budget:201,capacity:2,minMargin:0});
      assert.equal(two.ids.length,2);
      assert.equal(two.revenue,1400);
      assert.equal(two.profit,380);

      // Higher-ranked offers must stop consuming capacity once their channel
      // or their customer's contact eligibility changes after generation.
      const firstCustomer = expanded.offers.find(o => o.title !== 'review-25').customer;
      const titles = async () => (await getDecisionInputs(db,1400)).offers.map(o => o.title);
      await asRole(db,'none',() => db.query(
        "UPDATE public.customers SET sms_undeliverable_at=now(), sms_undeliverable_reason='blocked' WHERE id=$1",[firstCustomer]));
      assert.deepEqual(await titles(),['review-25']);
      await asRole(db,'none',async () => {
        await db.query("UPDATE public.customers SET sms_undeliverable_at=NULL, sms_undeliverable_reason=NULL, email='eligible@example.test' WHERE id=$1",[firstCustomer]);
        await db.query("UPDATE public.smart_suggestions SET recommended_channel='email' WHERE seller_id=$1 AND customer_id=$2 AND idempotency_key LIKE 'goal-shortlist-%'",[seller,firstCustomer]);
      });
      assert.deepEqual(await titles(),['review-25']);
      await asRole(db,'none',async () => {
        await db.query("UPDATE public.messaging_settings SET global_holdout_pct=20 WHERE seller_id=$1",[seller]);
        await db.query(`UPDATE public.smart_suggestions SET customer_id=(
          SELECT c.id FROM public.customers c WHERE c.seller_id=$1 AND c.consent_sms AND c.phone IS NOT NULL
            AND c.sms_undeliverable_at IS NULL AND NOT c.archived_for_marketing AND app.in_global_holdout($1,c.id)
          ORDER BY c.id LIMIT 1
        ) WHERE seller_id=$1 AND idempotency_key='goal-shortlist-25'`,[seller]);
      });
      assert.deepEqual(await titles(),[]);
      await asRole(db,'none',() => db.query("UPDATE public.messaging_settings SET global_holdout_pct=0 WHERE seller_id=$1",[seller]));
      assert.deepEqual(await titles(),['review-25']);
      await asRole(db,'none',() => db.query(`INSERT INTO public.action_kind_switches(seller_id,kind,enabled,note)
        VALUES($1,'winback',false,'pilot') ON CONFLICT(seller_id,kind) DO UPDATE SET enabled=false,note='pilot'`,[seller]));
      assert.deepEqual(await titles(),[]);

    });
  } finally { await db.end(); }
});

test('two affordable actions beat the top individual offer in a 14-customer store', async () => {
  const db=client();
  await db.connect();
  const seller=seedUuid('seller:negarin');
  try {
    await asClaims(db,ownerOf(seller),async () => {
      await asRole(db,'none',async () => {
        await db.query("UPDATE public.smart_suggestions SET expires_at=now() WHERE seller_id=$1 AND status='pending_approval'",[seller]);
        await db.query("UPDATE public.messaging_settings SET messaging_enabled=true, global_holdout_pct=0, monthly_marketing_budget=NULL WHERE seller_id=$1",[seller]);
        for(let i=0;i<14;i++){
          const {rows:[customer]}=await db.query("INSERT INTO public.customers (seller_id,code,phone,consent_sms) VALUES ($1,$2,$3,true) RETURNING id",[seller,'PAIR-'+i,'0920100'+String(i).padStart(4,'0')]);
          await db.query(`INSERT INTO public.smart_suggestions(seller_id,customer_id,engine,suggestion_type,title,description,reason_code,reason_metadata_json,confidence_score,
            expected_revenue,expected_cost,expected_net_profit,risk_level,recommended_channel,recommended_tone,recommended_incentive,status,idempotency_key,expires_at)
            VALUES($1,$2,'customer','winback',$3,'d','segment_at_risk','{}',1,$4,$5,20,'low','sms','empathetic','none','pending_approval',$3,now()+interval '1 day')`,
            [seller,customer.id,'pair-'+i,i<12?1010:1000,i<12?100:50]);
        }
      });
      const {offers}=await getDecisionInputs(db,2000,100);
      const limits={gap:2000,capacity:2,budget:100,minMargin:0};
      const previous=[...offers].sort((a,b)=>b.revenue-a.revenue).slice(0,12);
      assert.equal(choosePortfolio(previous,limits).revenue,1010);
      assert.equal(choosePortfolio(offers,limits).revenue,2000);
    });
  } finally { await db.end(); }
});
