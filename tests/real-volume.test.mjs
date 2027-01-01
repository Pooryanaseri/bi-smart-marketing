import {test} from 'node:test';
import assert from 'node:assert/strict';
import {windows,compare,reference,physical,volume,campaignVolume,advice} from '../src/modules/kpi/volume.ts';
import {ruleAnswer,ruleIntent} from '../src/lib/assistant.mjs';
import {client,ownerOf,asClaims} from './helpers.mjs';
import {SEED_ANCHOR,seedUuid} from '../scripts/seed.mjs';
const [a,b,y]=windows('2026-10-01');
const period=(q,p)=>({industry:'fashion',buyers:23,known:40,days:23,orders:40,profit:1000,months:6,branches:{A:300},
 sales:q.reduce((s,n,i)=>s+n*p[i],0),items:q.map((n,i)=>({q:n,v:p[i]*n,id:String(i),name:'sku'+i}))});
const old=period([1000,600,400],[100,100,100]);
const now=period([750,450,300],[200,200,200]);
const calc=(n,o=old)=>compare(n,o,a,b);
test('complete Persian months, comparable half last year and no current partial month',()=>{
 assert.deepEqual([a.from,a.until,b.from,b.until,y.from,y.until],['2026-03-21','2026-09-23','2025-09-23','2026-03-21','2025-03-21','2025-09-23']);
 assert.equal(windows('2026-03-21')[0].until,'2026-03-21');
});
test('doubling prices with 50% nominal growth is a 25% volume fall, even above the old price cap',()=>{
 const r=calc(now);
 assert.deepEqual([r.nominal,r.price,r.real,r.units,r.hidden,r.mix],[.5,2,-.25,-.25,true,0]);
 assert.match(advice(r,r),/کمتر/);
 assert.equal(calc({...now,profit:-500}).profit,-1250);
 assert.equal(calc({...now,profit:null}).profit,null);
 assert.equal(calc({...now,orders:0,sales:0}).real,null);
 assert.equal(calc({...now,known:5}).buyers,null);
});
test('mix shift is not inflation; price relatives are reversible and quantity weighted',()=>{
 const x=period([20,100,30],[1,60,2]),z=period([100,20,30],[1,60,2]);
 const r=calc(x,z);
 assert.equal(r.price,1);assert.equal(r.units,0);assert.ok(r.mix>0);
 const d=period([15,250,200],[3,60,2]);
 assert.ok(Math.abs(calc(d,z).price*calc(z,d).price-1)<1e-10);
 assert.ok(calc(d,z).price<1.15);
});
test('missing months, unmatched items, sparse reference and incomplete coverage do not imply zero inflation',()=>{
 assert.equal(calc({...now,months:5}).real,null);
 const low={...now,sales:700000};
 assert.equal(calc(low).real,null);
 assert.equal(calc({...now,items:now.items.slice(1)}).price,null);
 const values=Object.fromEntries([...a.months.map(k=>[k,200]),...b.months.map(k=>[k,100])]);
 const series=()=>JSON.stringify({fashion:{source:'https://example.test/index',base:'test',values}});
 assert.equal(compare(low,old,a,b,series()).price,2);
 assert.equal(reference('cafe',a,b,series()),null);
 delete values[a.from];assert.equal(reference('fashion',a,b,series()),null);
});
test('same branches, Persian explicit package sizes, no guessed weights or mixed packs',()=>{
 const measured={...now,industry:'beauty',items:now.items.map(x=>({...x,name:'عطر ۵۰ میلی‌لیتر'}))};
 assert.equal(physical(measured).total,75000);
 measured.items[1].name='عطر ۵۰ میلی‌لیتر + هدیه';
 assert.equal(physical(measured),null);
 assert.equal(physical({...now,industry:'jewelry'}),null);
 const r=calc({...now,branches:{A:150,B:250}});
 assert.ok(r.changed);assert.equal(r.sameStore,-.5);
});
test('assistant explicitly distinguishes nominal and real',()=>{
 assert.equal(ruleIntent('رشد واقعی فروش من چقدر است؟'),'sales_report');
 assert.match(ruleAnswer('sales_report',{realSales:true,nominal:.5,price:1,real:-.25,sales:300,priorSales:200,from:a.from,base:b.from,note:''}),/تغییر واقعی/);
});
test('store ledger matches invoice totals without line multiplication',async()=>{
 const db=client();await db.connect();
 try{await asClaims(db,ownerOf(seedUuid('seller:negarin')),async()=>{
  const r=(await volume(db,SEED_ANCHOR)).prior;
  const row=(await db.query("select count(*)::int n,sum(subtotal-discount_amount)::float8 sales from public.v_valid_invoices where seller_id=app.current_seller_id() and status='completed' and purchased_at>=app.day_start($1::date) and purchased_at<app.day_start($2::date)",[r.w.from,r.w.until])).rows[0];
  assert.ok(row.n>0);assert.equal(row.n,r.a.orders);assert.equal(row.sales,r.a.sales);
  assert.ok(Array.isArray(await campaignVolume(db,SEED_ANCHOR)));
 })}finally{await db.end()}
});
import {assess} from '../src/modules/support/diagnosis.ts';
test('28-day diagnostic flags hidden contraction and resists a price-only drop',()=>{
 const a={n:20,sales:2000,days:18,buyers:18,identified:20,top:200,repeat:2,margin:20};
 const b={...a,sales:3000};
 assert.equal(assess(a,b,true,2).alerts[0].title,'افت پنهان فروش با افزایش قیمت');
 assert.equal(assess(a,{...a,sales:1000},true,.5).alerts.length,0);
});
