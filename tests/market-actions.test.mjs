import {test} from 'node:test';
import assert from 'node:assert/strict';
import {evidence,responseFor} from '../src/modules/competitors/response.ts';

const now=Date.parse('2026-12-31T09:00:00Z');
const s={id:'source',url:'https://example.ir/x',kind:'web'};
const offer={tracking_id:'offer',alert:'competitor_lower',availability:'in_stock',checked_at:new Date(now),
  product_name:'نمونه',our_price:'150000',cost_price:'120000',competitor_price:'100000'};
const p={industry:'fashion',niche:'',model:'normal',noDiscount:false,noContact:true};
const pool=[{segment:'VIP'},{inquiry:true},{segment:'At Risk',late:true},{segment:'New',creditBlocked:true}];

test('only fresh in-stock lower offers enter margin decisions and material changes invalidate a draft',()=>{
  const base=evidence(s,offer,now);
  assert.equal(base.margin,-20000);
  for(const change of [{availability:'unknown'},{availability:'out_of_stock'},{alert:'none'},{alert:'stale'},
    {checked_at:new Date(now-8*86400000)},{checked_at:new Date(now+1000)},{competitor_price:160000}])
    assert.equal(evidence(s,{...offer,...change},now),null);
  for(const change of [{cost_price:50000},{competitor_price:90000},{our_price:180000}])
    assert.notEqual(evidence(s,{...offer,...change},now).version,base.version);
  assert.equal(evidence(s,{...offer,checked_at:new Date(now-3600000)},now).version,base.version);
});

test('avoid loss, missing costs and prohibited discounts, allow only eligible groups',()=>{
  const idea=(cost,profile=p,g)=>responseFor(evidence(s,{...offer,cost_price:cost},now),profile,pool,g);
  assert.equal(idea(120000).goal,'profit');
  assert.equal(idea(120000).group,'inquiry');
  assert.equal(idea(120000,p,'At Risk').group,'inquiry');
  assert.equal(idea(120000,{...p,model:'credit'},'New').group,'inquiry');
  assert.equal(idea(120000,p,'VIP').group,'VIP');
  assert.equal(evidence(s,{...offer,cost_price:50000},now).extraPercent,100);
  assert.match(idea(50000).action,/سناریو/);
  for (const a of [idea(120000),idea(null),idea(0),idea(50000,{...p,noDiscount:true})])
    assert.match(a.action,/قیمت را حفظ/);
});

test('sector-specific trials use human observations even before the first sale',()=>{
  const source={...s,observation:'gift',observed_at:new Date(now)};
  const e=evidence(source,undefined,now);
  for(const [industry,niche,pattern] of [['fashion','',/سایز/],['beauty','پوست',/اصالت/],['beauty','عطر',/غلظت/],['cafe','',/سرو/]]){
    const trial=responseFor(e,{...p,industry,niche},[]);
    assert.equal(trial.group,'prospect');
    assert.match(trial.action,pattern);
  }
  assert.equal(evidence(source,undefined,now+8*86400000),null);
  assert.notEqual(evidence({...source,observation:'stock'},undefined,now).version,e.version);
});

test('Telegram amount without a verified product can only initiate an internal check',()=>{
  const tg={...s,kind:'telegram',url:'https://t.me/sample',post_id:'5',post_at:new Date(now),price_toman:'1000'};
  const e=evidence(tg,offer,now);
  assert.equal(e.kind,'verify');
  assert.equal(e.margin,undefined);
  assert.match(responseFor(e,p,pool,'VIP').action,/تطابق/);
  assert.equal(evidence({...tg,price_toman:null},undefined,now),null);
});

import {marketEvidence} from '../src/modules/competitors/response.ts';
import {client,ownerOf,asClaims} from './helpers.mjs';
import {seedUuid} from '../scripts/seed.mjs';

test('site evidence is seller-bound and requires an active matched product with a confirmed price',async()=>{
  const db=client(), seller=seedUuid('seller:negarin'), owner=ownerOf(seller);
  await db.connect();
  try {
    await asClaims(db,owner,async()=>{
      const one=async(sql,args=[])=>(await db.query(sql,args)).rows[0];
      const claims=async c=>one("select set_config('request.jwt.claims',$1,true)",[JSON.stringify(c)]);
      const link='https://market.example.ir/item';
      const {id}=await one("insert into public.market_sources(url,kind) values($1,'web') returning id",[link]);
      const {day}=await one("select current_date::text as day");
      assert.equal(await marketEvidence(db,id,day),null);
      const {site}=await one("select public.add_competitor_site('فروشگاه نمونه','market.example.ir','بررسی مجاز صفحات عمومی با اجازه فروشگاه نمونه') site");
      const product=await one('select id from public.products where sale_price>1000 order by sku limit 1');
      const {track}=await one("select public.track_competitor_product($1,'فروشگاه نمونه',$2,$3) track",[product.id,site.source,link]);
      await one("select public.request_competitor_check($1,'market-approved-test')",[track.tracking_id]);
      await claims({...owner,sub:'00000000-0000-0000-0000-00000000a0be'});
      await db.query('set local role app_worker');
      const job=await one('select * from public.claim_competitor_checks(20) where tracking_id=$1',[track.tracking_id]);
      await one("select public.complete_competitor_check($1,true,100,'in_stock')",[job.check_id]);
      await db.query('set local role authenticated');
      await claims(owner);
      assert.equal(await marketEvidence(db,id,day),null);
      await one('update public.market_sources set matched_id=$1,matched_at=now(),matched_name=p.name,matched_sku=p.sku from public.products p where market_sources.id=$2 and p.id=$3',[track.tracking_id,id,product.id]);
      assert.equal((await marketEvidence(db,id,day)).kind,'price');
      await claims(ownerOf(seedUuid('seller:arian')));
      assert.equal(await marketEvidence(db,id,day),null);
      await claims(owner);
      await one("select public.set_competitor_tracking_status($1,'paused')",[track.tracking_id]);
      assert.equal(await marketEvidence(db,id,day),null);
    });
  } finally {await db.end();}
});

test('a confirmed price with incomplete local evidence stays a price but can only trigger verification',()=>{
  const price=evidence(s,offer,now);
  const plan=responseFor({...price,reviewReason:'موجودی نامشخص است.'},p,pool,'VIP');
  assert.equal(price.kind,'price');
  assert.equal(plan.market.reviewOnly,true);
  assert.deepEqual(plan.available,['prospect']);
  assert.match(plan.action,/موجودی نامشخص/);
  assert.doesNotMatch(plan.reason,/سود ناخالص هر واحد/);
});
