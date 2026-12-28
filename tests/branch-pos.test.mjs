import {before,after,test} from 'node:test';
import assert from 'node:assert/strict';
import {randomUUID} from 'node:crypto';
import {asClaims,client,expectSqlError,ownerOf} from './helpers.mjs';
import {seedUuid} from '../scripts/seed.mjs';
const seller=seedUuid('seller:negarin');
let db;
before(async()=>{db=client();await db.connect();});
after(()=>db.end());
const value=async(sql,args)=>(await db.query(sql,args)).rows[0].v;
test('two branches share a customer and record each device sale once',async()=>{
  await asClaims(db,ownerOf(seller),async()=>{
    const report=()=>value('SELECT public.pos_overview() v');
    const before=await report();
    const product=await value("SELECT public.quick_product('آزمایش صندوق شعبه',10000,5000,10,$1) v",[randomUUID()]);
    const devices=[];
    for(const name of ['جم','بوشهر']){
      const branch=await value('SELECT public.pos_add_branch($1) v',[name]);
      devices.push(await value("SELECT public.pos_bind_device($1,'صندوق یک') v",[branch]));
    }
    function payload(){return {idempotency_key:randomUUID(),phone:'09129998891',name:'مشتری دو شعبه',items:[{product_id:product,quantity:1,unit_price:10000}]};}
    const sale=(token,p)=>value('SELECT public.pos_sale($1,$2) v',[token,JSON.stringify(p)]);
    const first=payload();
    const invoice=await sale(devices[0],first);
    assert.equal((await sale(devices[0],first)).invoice_id,invoice.invoice_id);
    await expectSqlError(db,'SELECT public.pos_sale($1,$2)',[devices[1],JSON.stringify(first)],'P0001');
    assert.equal((await sale(devices[1],payload())).customer_id,invoice.customer_id);
    assert.equal(await value("select invoice_id v from public.discovery_receipts('جم')"),invoice.invoice_id);
    assert.notEqual(await value("select invoice_id v from public.discovery_receipts('بوشهر')"),invoice.invoice_id);
    const after=await report();
    assert.equal(after.total.invoices-before.total.invoices,2);
    assert.equal(after.total.customers-before.total.customers,1);
    assert.equal(after.total.amount-(before.total.amount??0),20000);
    for(const b of after.branches) assert.deepEqual([b.invoices,b.customers,b.amount],[1,1,10000]);
    const anon={...payload(),name:'',phone:'',pay:'cash'};
    const receipt=await sale(devices[0],anon);
    assert.ok(!receipt.customer_id);
    assert.equal((await sale(devices[0],anon)).invoice_id,receipt.invoice_id);
    const totals=(await report()).total;
    assert.equal(totals.invoices,after.total.invoices+1);
    assert.equal(totals.customers,after.total.customers);
    assert.equal(totals.amount,after.total.amount+10000);
    await expectSqlError(db,'SELECT public.pos_sale($1,$2)',[devices[0],JSON.stringify({...anon,idempotency_key:randomUUID(),pay:'credit'})],'22023');
    const offline=await sale(devices[0],{...payload(),name:'',phone:'09129998889',channel:'referral',captured_at:new Date().toISOString(),expected_total:10000});
    assert.equal(await value('select acquisition_channel v from public.customers where id=$1',[offline.customer_id]),'referral');
    const id=after.devices[0].id;
    await db.query('SELECT public.pos_revoke_device($1)',[id]);
    assert.equal((await report()).devices.length,1);
  });
});

test('alternate phone, date of capture and replay after an uncertain acknowledgment',async()=>{
  await asClaims(db,ownerOf(seller),async()=>{
    const branch=await value("SELECT public.pos_add_branch('صندوق همراه') v");
    const device=await value("SELECT public.pos_bind_device($1,'گوشی') v",[branch]);
    const product=await value("SELECT public.quick_product('آزمایش ثبت محلی',1000,500,10,$1) v",[randomUUID()]);
    const primary={phone:'09129998893',name:'مشتری صندوق',items:[{product_id:product,quantity:1,unit_price:1000}],idempotency_key:randomUUID()};
    const submit=p=>value('SELECT public.pos_sale($1,$2) v',[device,JSON.stringify(p)]);
    const c=(await submit(primary)).customer_id;
    await db.query('SELECT public.pos_add_phone($1,$2,$3)',[device,c,'09129998894']);
    assert.equal(await value("SELECT id v FROM public.pos_find_customers($1,'۸۸۹۴')",[device]),c);
    const offline={...primary,idempotency_key:randomUUID(),phone:'09129998894',captured_at:new Date(Date.now()-86400000).toISOString(),expected_total:1000};
    const sale=await submit(offline);
    assert.equal(sale.customer_id,c);
    assert.equal(await value('SELECT purchased_at=$2::timestamptz v FROM public.invoices WHERE id=$1',[sale.invoice_id,offline.captured_at]),true);
    assert.equal((await submit(offline)).invoice_id,sale.invoice_id);
    assert.equal(await value("SELECT (purchased_at AT TIME ZONE app.business_tz())::date=($2::timestamptz AT TIME ZONE app.business_tz())::date v FROM public.invoices WHERE id=$1",[sale.invoice_id,offline.captured_at]),true);
    const other=await submit({...primary,idempotency_key:randomUUID(),phone:'09129998895'});
    await expectSqlError(db,'SELECT public.pos_add_phone($1,$2,$3)',[device,other.customer_id,offline.phone],'P0001');
  });
});
