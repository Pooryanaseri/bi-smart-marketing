import {extractPagePrice,toToman} from '../../src/lib/page-price.mjs';

const clean=x=>typeof x==='string' ? x.replace(/<[^>]{0,250}>/g,' ').replace(/\s+/g,' ').trim().slice(0,150) : '';
export function catalogItems(html, address) {
  const root=new URL(address), found=new Map();
  function add(raw,title,product) {
    if(typeof raw!=='string'||!raw||found.size>=60) return;
    let u;
    try {u=new URL(raw.replaceAll('&amp;','&'),root);} catch {return;}
    if(u.origin!==root.origin || u.protocol!=='https:' || u.username || u.password ||
       /auth|token|secret|session|password|\/cart\b|checkout|logout|add-to-cart/i.test(u.href)) return;
    u.hash='';
    for (const k of [...u.searchParams.keys()]) if (/^(utm_|gclid|fbclid)/i.test(k)) u.searchParams.delete(k);
    const item=clean(title);
    if(u.href===root.href||u.href.length>500||item.length<2||found.has(u.href)) return;
    const tags={};
    let price=null;
    if(product) {
      if(clean(product.category)) tags.category=clean(product.category);
      const hit=extractPagePrice('<script type="application/ld+json">'+JSON.stringify(product).replaceAll('<','\\u003c')+'</script>',true);
      if(hit && /^(IRR|IRT|TOMAN|RIAL|ریال|تومان)$/i.test(hit.currency??'')){
        const n=toToman(hit.price,hit.currency);
        if(Number.isSafeInteger(n)&&n>0&&n<=999999999999) price=n;
        tags.availability=hit.availability;
      }
    }
    found.set(u.href,{item,link:u.href,price,tags});
  }
  function walk(x,depth=0){
    if(!x||typeof x!=='object'||depth>9||found.size>=60)return;
    if(Array.isArray(x)){for(const value of x)walk(value,depth+1);return;}
    if([].concat(x['@type']).includes('Product')) add(x.url||x.offers?.url||x['@id'],x.name,x);
    if(x['@type']==='ListItem' && /\/(product|products|item|p)\//i.test(x.url)) add(x.url,x.name);
    for(const k of ['@graph','mainEntity','itemListElement','item']) walk(x[k],depth+1);
  }
  for(const m of html.matchAll(/<script[^>]*type\s*=\s*["']application\/ld\+json["'][^>]*>([\s\S]*?)<\/script>/gi)){
    try{walk(JSON.parse(m[1]));}catch{ /* ignore broken fragments */ }
  }
  for(const m of html.matchAll(/<a\b[^>]{0,1024}?\bhref\s*=\s*["']([^"'<>]{1,500})["'][^>]{0,1024}>([\s\S]{0,900}?)<\/a>/gi)){
    if(/\/(?:products?|item|p|shop|goods|کالا|محصول)\//i.test(m[1]))
      add(m[1],clean(m[2])||m[2].match(/\balt=["']([^"']+)/i)?.[1]);
  }
  return [...found.values()];
}

// One approved entry page per seller per tick. No recursive crawling or network inside a transaction.
export async function discover(db,seller,fetchPage) {
  const tx=async fn=>{
    await db.query('BEGIN');
    try{
      await db.query('SET LOCAL ROLE app_worker');
      await db.query("SELECT set_config('request.jwt.claims',$1,true)",[JSON.stringify({seller_id:seller,role:'authenticated',sub:'00000000-0000-0000-0000-00000000a0be'})]);
      const value=await fn();
      await db.query('COMMIT');
      return value;
    }catch(e){await db.query('ROLLBACK');throw e;}
  };
  const site=await tx(async()=>{
    const s=(await db.query(
      "SELECT s.id,s.url,c.config FROM public.market_sources s JOIN public.competitor_connectors c "+
      "ON c.seller_id=s.seller_id AND regexp_replace(split_part(s.url,'/',3),'^www[.]','')=c.config->>'host' "+
      "WHERE s.catalog AND s.kind='web' AND c.enabled AND c.adapter='web_page' AND c.legal_attestation IS NOT NULL "+
      "AND (c.circuit_open_until IS NULL OR c.circuit_open_until<=now()) AND (s.scanned_at IS NULL OR s.scanned_at < now()-interval '24 hours') "+
      "ORDER BY s.scanned_at NULLS FIRST,s.id LIMIT 1 FOR UPDATE OF s SKIP LOCKED")).rows[0];
    if(s) await db.query("UPDATE public.market_sources SET scanned_at=now(),scan_status='checking' WHERE id=$1",[s.id]);
    return s;
  });
  if(!site) return 0;
  let products=[],status='error';
  try{
    const u=new URL(site.url);
    if(u.port||u.username||u.password) throw Error('invalid address');
    products=catalogItems(await fetchPage(u.href,site.config),site.url);
    status=products.length?'found':'empty';
  }catch{ /* report only a generic failure */ }
  return tx(async()=>{
    const live=await db.query("UPDATE public.market_sources SET scan_status=$2 WHERE id=$1 AND catalog",[site.id,status]);
    if(!live.rowCount||!products.length)return 0;
    const added=await db.query(
      "INSERT INTO public.market_events(source_id,origin,item,link,price,tags) "+
      "SELECT $1,'product',x.item,x.link,x.price,x.tags FROM jsonb_to_recordset($2) x(item text,link text,price bigint,tags jsonb) "+
      "LEFT JOIN LATERAL (SELECT item,price,tags FROM public.market_events WHERE source_id=$1 AND origin='product' AND link=x.link ORDER BY occurred DESC LIMIT 1) old ON true "+
      "WHERE (old.item,old.price,old.tags) IS DISTINCT FROM (x.item,x.price,x.tags)",[site.id,JSON.stringify(products)]);
    return added.rowCount;
  });
}
