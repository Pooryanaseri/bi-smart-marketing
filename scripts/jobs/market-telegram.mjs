// Dedicated opt-in poller. Only a numeric channel bound by the operator AND
// a matching public handle saved by the shop can write an observation.
import pg from 'pg';
import { activeSellers, jobsDatabaseUrl } from '../lib/jobs-db.mjs';
import { isMain } from '../lib/is-main.mjs';

import { extractMarketText } from '../../src/lib/market-text.mjs';
export { amount } from '../../src/lib/market-text.mjs';

export function signal(update, bindings) {
  const msg=update?.message;
  const origin=msg?.forward_origin;
  const forwarded=msg?.chat?.type==='private' && !msg.from?.is_bot &&
    Number.isSafeInteger(msg.from?.id) && msg.from.id===msg.chat.id && origin?.type==='channel';
  const p = forwarded ? {...msg,chat:origin.chat,forward_origin:null,date:origin.date,message_id:origin.message_id,edit_date:null}
    : update?.channel_post ?? update?.edited_channel_post;
  if (p?.chat?.type!=='channel' || !Number.isSafeInteger(p.chat.id) || p.chat.id>=0 ||
      !Number.isSafeInteger(p.message_id) || p.message_id<=0 ||
      !Number.isSafeInteger(p.date) || p.date<=0 || p.forward_origin || p.audio || p.voice ||
      !/^[a-z][a-z0-9_]{4,31}$/i.test(p.chat.username??'')) return null;
  const handle=p.chat.username.toLowerCase();
  const sellers=bindings.filter(b=>forwarded ? b.sender===String(msg.from.id) :
    !b.sender && b.channel===String(p.chat.id) && b.handle===handle).map(b=>b.seller);
  if (!sellers.length) return null;
  return { sellers, url:'https://t.me/'+handle, id:p.message_id, date:p.date, edited:p.edit_date??p.date,
    forwarded, ...extractMarketText(p.text??p.caption??'') };
}

export async function applySignal(db,seller,event) {
  if (!event.sellers.includes(seller)) return 0;
  await db.query('BEGIN');
  try {
    await db.query('SET LOCAL ROLE app_worker');
    await db.query("SELECT set_config('request.jwt.claims',$1,true)", [JSON.stringify({
      seller_id:seller,role:'authenticated',sub:'00000000-0000-0000-0000-00000000a0be'
    })]);
    const inserted=await db.query(
      "INSERT INTO public.market_events(source_id,origin,occurred,item,link,price,tags,external_key) "+
      "SELECT id,$1,to_timestamp($2),$3,$4,$5,$6,$7 FROM public.market_sources WHERE url=$8 AND kind='telegram' "+
      "ON CONFLICT DO NOTHING",
      [event.forwarded?'forward':'channel',event.edited,event.item,event.url+'/'+event.id,event.price,event.tags,
       'tg:'+event.id+':'+event.edited,event.url]);
    const result=await db.query(
      "UPDATE public.market_sources SET post_id=$2,post_at=to_timestamp($3),price_toman=$4 " +
      "WHERE seller_id=$1 AND kind='telegram' AND url=$5 AND (post_id IS NULL OR post_id<$2 OR (post_id=$2 AND post_at<to_timestamp($3)))",
      [seller,event.id,event.edited,event.price,event.url]);
    await db.query('COMMIT');
    return Math.max(inserted.rowCount,result.rowCount);
  } catch(e) { await db.query('ROLLBACK').catch(()=>{}); throw e; }
}

export async function poll(db,token,bindings,offset,request=fetch) {
  const response=await request('https://api.telegram.org/bot'+token+'/getUpdates',{
    method:'POST',redirect:'error',signal:AbortSignal.timeout(38000),
    headers:{'Content-Type':'application/json'},
    body:JSON.stringify({offset,timeout:25,allowed_updates:['channel_post','edited_channel_post',...(bindings.some(b=>b.sender)?['message']:[])]})
  });
  if (!response.ok) throw new Error('telegram');
  const body=await response.json();
  if (!body.ok || !Array.isArray(body.result)) throw new Error('updates');
  const events=body.result.map(u=>signal(u,bindings)).filter(Boolean);
  if (events.length) {
    const active=new Set((await activeSellers(db)).map(s=>s.id));
    for (const event of events) for (const seller of event.sellers) {
      if (active.has(seller)) await applySignal(db,seller,event);
    }
  }
  // Acknowledge only after commit. Replays after restart are harmless.
  return body.result.length ? body.result.at(-1).update_id+1 : offset;
}

async function main() {
  const token=process.env.KIMIA_MARKET_BOT_TOKEN;
  const bindings=JSON.parse(process.env.KIMIA_MARKET_CHANNELS||'[]');
  if (!/^\d+:[A-Za-z0-9_-]{20,}$/.test(token??'') || !Array.isArray(bindings) || !bindings.length ||
      !bindings.every(b=>(b.sender ? typeof b.sender==='string' && /^[1-9]\d{1,17}$/.test(b.sender) : /^-\d+$/.test(b.channel) && typeof b.channel==='string' && /^[a-z][a-z0-9_]{4,31}$/.test(b.handle)) &&
        /^[0-9a-f]{8}(-[0-9a-f]{4}){3}-[0-9a-f]{12}$/.test(b.seller))) throw new Error('config');
  const db=new pg.Client({connectionString:jobsDatabaseUrl()});
  db.on('error',()=>process.exit(1));
  await db.connect();
  try {
    let offset;
    while (true) offset=await poll(db,token,bindings,offset);
  } finally { await db.end(); }
}
if (isMain(import.meta.url)) main().catch(()=>{
  console.error('Market Telegram stopped. Check bindings, connection and dedicated bot configuration.');
  process.exitCode=1;
});
