import {test} from 'node:test';
import assert from 'node:assert/strict';
import {marketLink,choices} from '../src/modules/competitors/watch.ts';
import {amount,signal,poll} from '../scripts/jobs/market-telegram.mjs';
import {asClaims,client,expectSqlError,ownerOf,tenant} from './helpers.mjs';
import {seedUuid} from '../scripts/seed.mjs';

test('market links normalize public profiles, preserve product variants and refuse private/special paths',()=>{
  assert.equal(marketLink('t.me/s/Example/23?single').url,'https://t.me/example');
  assert.equal(marketLink('instagram.com/Example/?igsh=q').url,'https://www.instagram.com/example/');
  assert.equal(marketLink('shop.example.ir/p?id=6&utm_source=a#title').url,'https://shop.example.ir/p?id=6');
  for(const url of ['http://example.org','https://x@y.ir','javascript:alert(1)','t.me/+invite','t.me/c/123/345',
    't.me/joinchat/123','instagram.com/p/123','127.1','[::1]','localhost','x.ir?token=123']) assert.equal(marketLink(url),null,url);
  assert.ok(choices('fashion').includes('collection'));
  assert.ok(choices('beauty').includes('sample'));
  assert.ok(choices('cafe').includes('menu'));
});

test('only one explicit amount in a separate price line, no guesses',()=>{
  assert.equal(amount('عطر ۵۰ میل\nقیمت: ۱٬۲۰۰٬۰۰۰ ریال'),120000);
  assert.equal(amount('قیمت ٥٠٠٠ تومان'),5000);
  for(const raw of ['قیمت ۱۵۰ تومن','قیمت ۴۹ ریال','قیمت ۱,۲۳۴,۵ تومان','قیمت ۵۰۰ تومان\nارسال رایگان',
    'قیمت ۴۵۰ تومان\nقیمت ۶۰ تومان','قیمت ۵۰۰ تومان\nتخفیف','تلفن ۰۹۱۲','قیمت ۸۵۰']) assert.equal(amount(raw),null);
});

test('Telegram requires an authorized numeric channel and matching public handle, ignores private and audio updates',async()=>{
  const bindings=[{channel:'-123',handle:'sample',seller:'s'}];
  const p={chat:{type:'channel',id:-123,username:'Sample'},message_id:43,date:1723000000,text:'قیمت ۹۰۰ تومان'};
  for (const u of [{message:p},{channel_post:{...p,voice:{}}},{channel_post:{...p,forward_origin:{}}},
    {channel_post:{...p,chat:{...p.chat,id:-222}}},{channel_post:{...p,chat:{...p.chat,username:'other'}}}])
    assert.equal(signal(u,bindings),null);
  const event=signal({channel_post:p},bindings);
  assert.equal(event.price,900);
  assert.equal(event.text,undefined);
  const req=async(_,init)=>{
    assert.deepEqual(JSON.parse(init.body).allowed_updates,['channel_post','edited_channel_post']);
    return Response.json({ok:true,result:[{update_id:64,message:p}]});
  };
  assert.equal(await poll(null,'mock',bindings,50,req),65);
});

test('market sources isolate tenants, prevent price injection and deny staff',async()=>{
  const db=client(), a=seedUuid('seller:negarin'), b=seedUuid('seller:arian');
  await db.connect();
  try {
    await asClaims(db,ownerOf(a),async()=>{
      const add="INSERT INTO public.market_sources(url,kind) VALUES ('https://t.me/testcase','telegram')";
      await db.query(add);
      await expectSqlError(db,add,[],'23505');
      await expectSqlError(db,'UPDATE public.market_sources SET price_toman=1',[],'42501');
      await db.query("UPDATE public.market_sources SET observation='gift',observer=app.current_user_id(),observed_at=now()");
      for(const claims of [ownerOf(b),tenant(a)]) {
        await db.query("SELECT set_config('request.jwt.claims',$1,true)",[JSON.stringify(claims)]);
        assert.equal((await db.query("DELETE FROM public.market_sources WHERE url='https://t.me/testcase'")).rowCount,0);
        assert.equal((await db.query("SELECT id FROM public.market_sources WHERE url='https://t.me/testcase'")).rowCount,0);
      }
      await expectSqlError(db,add,[],'42501');
    });
  } finally { await db.end(); }
});
