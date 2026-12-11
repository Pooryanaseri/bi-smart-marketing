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
    const after=await report();
    assert.equal(after.total.invoices-before.total.invoices,2);
    assert.equal(after.total.customers-before.total.customers,1);
    assert.equal(after.total.amount-(before.total.amount??0),20000);
    for(const b of after.branches) assert.deepEqual([b.invoices,b.customers,b.amount],[1,1,10000]);
    const id=after.devices[0].id;
    await db.query('SELECT public.pos_revoke_device($1)',[id]);
    assert.equal((await report()).devices.length,1);
  });
});
