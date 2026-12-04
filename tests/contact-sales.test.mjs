import {test} from 'node:test';
import assert from 'node:assert/strict';
import {seedUuid} from '../scripts/seed.mjs';
import {asClaims,asRole,client,ownerOf} from './helpers.mjs';
import {getContactSales} from '../src/modules/goals/contact-sales.ts';

test('observed sales reconcile to invoices for each store; overlapping contacts only reclassify revenue', async () => {
  const db=client();
  await db.connect();
  try {
    for (const key of ['negarin','arian']) {
      const seller=seedUuid('seller:'+key);
      await asClaims(db,ownerOf(seller),async()=>{
        const inv=(await db.query("SELECT customer_id,purchased_at,(purchased_at AT TIME ZONE app.business_tz())::date::text AS day FROM public.v_valid_invoices WHERE status='completed' AND customer_id IS NOT NULL ORDER BY purchased_at LIMIT 1")).rows[0];
        assert.ok(inv);
        await asRole(db,'none',async()=>{
          for(const [i,outcome] of ['messaged','reached'].entries()) await db.query(
            "INSERT INTO public.call_logs(seller_id,customer_id,outcome,called_at,idempotency_key) VALUES($1,$2,$3,$4::timestamptz-interval '1 minute',$5)",
            [seller,inv.customer_id,outcome,inv.purchased_at,'ledger-fixture-'+i]);
        });
        const rows=await getContactSales(db,inv.day,inv.day);
        const actual=(await db.query("SELECT count(*)::int AS n,sum(subtotal-discount_amount)::float8 AS revenue FROM public.v_valid_invoices WHERE status='completed' AND purchased_at>=app.day_start($1::date) AND purchased_at<app.day_start($1::date+1)",[inv.day])).rows[0];
        assert.ok(rows.some(x=>x.kind==='overlap' && x.invoices>=1));
        assert.equal(rows.reduce((a,x)=>a+x.invoices,0),actual.n);
        assert.equal(rows.reduce((a,x)=>a+x.revenue,0),actual.revenue);
      });
    }
  } finally {await db.end();}
});
