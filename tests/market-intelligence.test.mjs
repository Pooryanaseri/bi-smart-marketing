import {test} from 'node:test';
import assert from 'node:assert/strict';
import {catalogItems} from '../scripts/lib/market-catalog.mjs';
import {signal} from '../scripts/jobs/market-telegram.mjs';
import {extractMarketText} from '../src/lib/market-text.mjs';
import {linksForRival,matches} from '../src/modules/competitors/watch.ts';
import {marketTrend} from '../src/modules/competitors/response.ts';
import {asClaims,client,ownerOf,tenant,expectSqlError} from './helpers.mjs';
import {seedUuid} from '../scripts/seed.mjs';

test('several public channels and websites in one profile, canonical links, atomic validation',()=>{
  const links=linksForRival('example.ir instagram.com/kimiashop/ t.me/kimiaShop/15 t.me/kimiashop');
  assert.deepEqual(links.map(l=>l.kind),['web','instagram','telegram']);
  assert.throws(()=>linksForRival('example.ir 127.0.0.1'));
  assert.throws(()=>linksForRival('x.ir '.repeat(11)));
});

test('catalog discovery restricts links, ignores duplicate cards and refuses multiple prices',()=>{
  const p={'@type':'Product',name:'عطر',url:'/product/1',category:'عطر زنانه',offers:{'@type':'Offer',priceCurrency:'IRR',price:1230000}};
  const html='<script type="application/ld+json">'+JSON.stringify([p,{...p,url:'/product/2',offers:[p.offers,p.offers]}])+
    '</script><a href="/product/1?utm_source=z">عطر</a><a href="/p/5">کرم</a>'+
    '<a href="https://bad.ir/product/1">خارج</a><a href="/cart/product/8">سبد</a><a href="/product/1?token=test">ورود</a>';
  const items=catalogItems(html,'https://store.example.ir/');
  assert.equal(items.length,3);
  assert.equal(items[0].price,123000);
  assert.equal(items[0].tags.category,p.category);
  assert.equal(items[1].price,null);
  assert.equal(items[2].item,'کرم');
});

test('forward from registered sender only, requires public channel origin and original time',()=>{
  const msg={chat:{id:1234,type:'private'},from:{id:1234},date:201,
    forward_origin:{type:'channel',chat:{id:-100012,type:'channel',username:'ShopSample'},message_id:19,date:101},
    caption:'محصول: قهوه\nقیمت: ۹۵٬۰۰۰ تومان'};
  const bindings=[{sender:'1234',seller:'A'},{sender:'1000',seller:'B'}];
  const e=signal({message:msg},bindings);
  assert.deepEqual(e.sellers,['A']);
  assert.equal(e.edited,101);
  assert.equal(e.url,'https://t.me/shopsample');
  assert.equal(e.price,95000);
  assert.equal(e.item,'قهوه');
  for(const change of [{forward_origin:null},{voice:{}},{from:{id:99}},{forward_origin:{type:'hidden_user'}},
    {forward_origin:{...msg.forward_origin,chat:{id:-23,type:'channel'}}}]){
    assert.equal(signal({message:{...msg,...change}},bindings),null);
  }
  assert.equal(signal({message:msg},[]),null);
});

test('promotion fields are review-only. Multiple amounts and phone numbers do not become prices',()=>{
  const p=extractMarketText('کالا: مانتو\nجشنواره ۱۵٪ تخفیف تا ۱۴۰۵/۱۲/۲۹\nارسال رایگان و فروش اقساطی\nقیمت ۷۵۰۰۰۰ تومان');
  assert.deepEqual(p.tags,{discount:15,until:'1405/12/29',festival:true,shipping:true,credit:true});
  assert.equal(p.price,null);
  assert.equal(extractMarketText('قیمت ۱۰۰ تومان\nقیمت ۲۰۰ تومان').price,null);
  assert.equal(extractMarketText('تلفن ۰۹۱۲۳۴۵۶۷۸۹').price,null);
});

test('matching respects volume, concentration, size, skin type and serving temperature',()=>{
  for(const [sector,item,other] of [['beauty','عطر رز ۵۰ میل','عطر رز ۱۰۰ میل'],['beauty','عطر گل edp','عطر گل edt'],
    ['fashion','پیراهن نخی xl','پیراهن نخی l'],['beauty','کرم پوست چرب','کرم پوست خشک'],['cafe','لاته بزرگ گرم','لاته بزرگ سرد']]){
    assert.deepEqual(matches(item,[{name:item},{name:other}],sector).map(p=>p.name),[item]);
  }
});

test('falling unit sales require a confirmed price signal, missed demand has a minimum count',()=>{
  assert.equal(marketTrend([{complete:true,days:12,stocked:true,sold:2,missed:2},{complete:true,days:12,stocked:true,sold:8,missed:0}]),'');
  assert.match(marketTrend([{complete:true,days:12,stocked:true,sold:2,missed:2},{complete:true,days:12,stocked:true,sold:8,missed:0}],'price'),/تهدید/);
  assert.match(marketTrend([{complete:true,days:12,stocked:true,sold:8,missed:4},{complete:true,days:12,stocked:true,sold:8,missed:1}]),/فرصت/);
});

test('history cannot be forged across sellers, read by cashiers or used to insert an automatic price',async()=>{
  const db=client(),a=seedUuid('seller:negarin'),b=seedUuid('seller:arian');
  await db.connect();
  try{
    await asClaims(db,ownerOf(a),async()=>{
      const {id}=(await db.query("INSERT INTO public.market_sources(url,kind,rival) VALUES('https://example.ir/intel','web','نمونه') RETURNING id")).rows[0];
      const add="INSERT INTO public.market_events(source_id,origin) VALUES($1,$2)";
      await db.query(add,[id,'image']);
      await expectSqlError(db,add,[id,'channel'],'42501');
      await expectSqlError(db,"UPDATE public.market_sources SET observation='gift' WHERE id=$1",[id],'42501');
      for (const c of [ownerOf(b),tenant(a)]) {
        await db.query("select set_config('request.jwt.claims',$1,true)",[JSON.stringify(c)]);
        await expectSqlError(db,add,[id,'image'],'42501');
        assert.equal((await db.query('SELECT FROM public.market_events WHERE source_id=$1',[id])).rowCount,0);
      }
    });
  } finally{await db.end();}
});

test('coverage and stock failures suppress competitive attribution',()=>{
  const prior={complete:true,days:10,stocked:true,sold:10,missed:0};
  for(const flag of [{days:2},{days:7},{complete:false},{stocked:false}])
    assert.equal(marketTrend([{...prior,sold:0,missed:7,...flag},prior],'price'),'');
  assert.equal(matches('شومیز زنانه سبز',[{name:'شومیز زنانه زرد'}],'fashion').length,0);
  assert.equal(matches('عطر رز ۵۰ میل',[{name:'عطر رز 50ml'}],'beauty').length,1);
  assert.equal(matches('ضد آفتاب مدل ۳ پوست مختلط',[{name:'ضد آفتاب مدل ۴ پوست مختلط'}],'beauty').length,0);
  assert.equal(matches('لاته دو شات',[{name:'لاته تک'}],'cafe').length,0);
});
