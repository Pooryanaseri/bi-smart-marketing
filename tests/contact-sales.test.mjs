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

test('two completed contacts, a sale and its later return reconcile without double counting', async () => {
  const db=client(), seller=seedUuid('seller:negarin'), day='2030-01-02';
  await db.connect();
  try {
    await asClaims(db,ownerOf(seller),async()=>{
      await asRole(db,'none',async()=>{
        const {id:customer}=(await db.query('SELECT id FROM public.customers WHERE seller_id=$1 LIMIT 1',[seller])).rows[0];
        for (const outcome of ['messaged','reached']) {
          await db.query("INSERT INTO public.call_logs(seller_id,customer_id,outcome,called_at,idempotency_key) VALUES($1,$2,$3,app.day_start($4::date),$5)",
            [seller,customer,outcome,day,'return-flow-'+outcome]);
        }
        await db.query("INSERT INTO public.invoices(seller_id,customer_id,order_number,status,subtotal,discount_amount,total_amount,purchased_at) VALUES($1,$2,'RETURN-FLOW','completed',100000,10000,90000,app.day_start($3::date)+interval '1 hour')",[seller,customer,day]);
        await db.query('INSERT INTO public.analytics_settings(seller_id,return_cost_per_order) VALUES($1,NULL) ON CONFLICT(seller_id) DO UPDATE SET return_cost_per_order=NULL',[seller]);
      });
      const read=()=>getContactSales(db,day,day);
      assert.deepEqual(await read(),[{kind:'overlap',invoices:1,revenue:90000,returned:0,returned_value:0,return_handling:0}]);
      await asRole(db,'none',()=>db.query("UPDATE public.invoices SET status='returned' WHERE seller_id=$1 AND order_number='RETURN-FLOW'",[seller]));
      const returned={kind:'overlap',invoices:0,revenue:0,returned:1,returned_value:90000,return_handling:null};
      assert.deepEqual(await read(),[returned]);
      for (const rate of [7500,0]) {
        await asRole(db,'none',()=>db.query('UPDATE public.analytics_settings SET return_cost_per_order=$1 WHERE seller_id=$2',[rate,seller]));
        assert.deepEqual(await read(),[{...returned,return_handling:rate}]);
      }
    });
  } finally {await db.end();}
});
