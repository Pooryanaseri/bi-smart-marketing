import {test} from 'node:test';
import assert from 'node:assert/strict';
import {asClaims,client,ownerOf,tenant,expectSqlError,asRole} from './helpers.mjs';
import {seedUuid,SEED_ANCHOR} from '../scripts/seed.mjs';
import {pairs} from '../src/modules/customer-intelligence/identity.ts';
import {comparisonLevel,rateLevel,effectLevel} from '../src/modules/kpi/confidence.ts';
import {volume,windows} from '../src/modules/kpi/volume.ts';
const store=seedUuid('seller:negarin');
async function run(fn){
 const db=client();await db.connect();
 try{await asClaims(db,ownerOf(store),()=>fn(db))}finally{await db.end()}
}
test('owner-only, reversible analysis links preserve original records, consent and distinct purchase dates',()=>run(async db=>{
 const email=crypto.randomUUID()+'@example.test';
 const [a,b]= (await db.query("insert into public.customers(code,email) values('link-a',$1),('link-b',$1) returning id",[email])).rows.map(r=>r.id);
 for(let i=1;i<=5;i++)await db.query("insert into public.invoices(customer_id,order_number,status,subtotal,total_amount,purchased_at) values($1,$2,'completed',500,500,app.day_start($3::date-$4::int))",[i%2?a:b,'quality-'+i,SEED_ANCHOR,i*7]);
 const pair=(await pairs(db)).find(x=>[a,b].includes(x.a)&&[a,b].includes(x.b));
 assert.ok(pair?.email);
 const review='select app.review_customer_pair($1,$2,$3,$4)';
 const args=[pair.a,pair.b,'same',pair.stamp];
 await expectSqlError(db,review,[pair.a,pair.b,'same','old'],'22023');
 await db.query(review,args);
 const read=async()=> (await db.query("select lifetime_orders,ipi_days,evidence->'values'->>'cycle_basis' basis from public.customer_rfm($1) where customer_id=any($2::uuid[])",[SEED_ANCHOR,[a,b]])).rows;
 const merged=await read();
 assert.equal(merged.length,1);assert.equal(merged[0].lifetime_orders,5);assert.equal(Number(merged[0].ipi_days),7);assert.equal(merged[0].basis,'personal');
 const raw=(await db.query("select count(distinct customer_id)::int n from public.invoices where customer_id=any($1::uuid[])",[[a,b]])).rows[0];
 assert.equal(raw.n,2);
 await db.query(review,[pair.a,pair.b,'undo','']);
 assert.equal((await read()).length,2);
 await db.query(review,[pair.a,pair.b,'different',pair.stamp]);
 assert.equal((await read()).length,2);
 await db.query("select set_config('request.jwt.claims',$1,true)",[JSON.stringify(tenant(store))]);
 await expectSqlError(db,review,args,'42501');
}));
test('replacement coverage and order caps leave the actual invoice ledger intact',()=>run(async db=>{
 const w=windows(SEED_ANCHOR)[0];
 const id=(await db.query('select id from public.products where seller_id=$1 limit 1',[store])).rows[0].id;
 const before=await volume(db,SEED_ANCHOR);
 await asRole(db,'none',async()=>db.query("update public.products set replacement_cost=cost_price+100000,replacement_cost_at=$1 where seller_id=$2",[SEED_ANCHOR,store]));
 const inv=(await db.query("insert into public.invoices(order_number,status,subtotal,total_amount,net_profit,purchased_at) values('bulk-q','completed',9500000000,9500000000,500,app.day_start($1::date-1)) returning id",[w.until])).rows[0];
 await db.query('insert into public.invoice_items(invoice_id,product_id,quantity,unit_price,cost_price,net_profit) values($1,$2,1,9500000000,10000,500)',[inv.id,id]);
 const r=(await volume(db,SEED_ANCHOR)).prior;
 assert.equal(r.a.sales,before.prior.a.sales+9500000000);assert.ok(r.a.special>=1);assert.ok(r.a.ordinary<r.a.sales);
 assert.equal(r.a.fresh,1);
 await asRole(db,'none',()=>db.query("update public.products set replacement_cost_at=$1::date-31 where seller_id=$2",[SEED_ANCHOR,store]));
 const old=(await volume(db,SEED_ANCHOR)).prior;
 assert.equal(old.a.restock,null);assert.equal(old.a.fresh,0);
}));
test('evidence distinguishes imprecise, missing and conflicting signals',()=>{
 assert.equal(comparisonLevel(false,true,100,40,1),'insufficient');
 assert.equal(comparisonLevel(true,true,100,40,1),'mixed');
 assert.equal(comparisonLevel(true,false,12,5,.7),'early');
 assert.equal(comparisonLevel(true,false,100,40,1),'ready');
 assert.equal(rateLevel(2,10,1).level,'early');
 assert.equal(rateLevel(4,10,1).level,'early');
 assert.equal(rateLevel(40,100,.4).level,'insufficient');
 assert.equal(effectLevel(10,15,300),'early');
 assert.equal(effectLevel(20,5,300),'ready');
});
