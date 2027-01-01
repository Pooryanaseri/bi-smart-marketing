'use server';
import { redirect } from 'next/navigation';
import { getSessionClaims } from '@/lib/auth';
import { guarded } from '@/lib/flash';
import { withTenant } from '@/lib/db';
import { mayPrepare } from '@/modules/team';
import { readOffer } from './image';
import { marketLink, observations, linksForRival, rivalName, relations } from '@/modules/competitors/watch';
import { addCompetitorSite, getConnectors, siteForUrl, trackProduct, setTrackingStatus } from '@/modules/competitors';

export async function changeSource(store: string, op: string, form: FormData) {
  await guarded(async () => {
    const claims = await getSessionClaims('/competitors');
    if (!claims || claims.seller_id !== store) throw new Error('فروشگاه تغییر کرده است. صفحه را تازه کنید.');
    const field = (name:string) => String(form.get(name) ?? '').trim();
    if(op==='image' && !await withTenant(claims,async db=>
      await mayPrepare(db,claims.seller_role) && !!(await db.query('SELECT id FROM public.market_sources WHERE id=$1',[field('id')])).rowCount))
      throw Error('دسترسی به منبع ندارید.');
    const image=op==='image' ? await readOffer(form.get('photo')) : null;
    const id = await withTenant(claims, async db => {
      if (!await mayPrepare(db,claims.seller_role)) throw new Error('اجازه ثبت منبع ندارید.');
      const rival=field('rival'),area=field('area'),relation=field('relation');
      if (rival.length>80 || area.length>80 || (relation && !Object.hasOwn(relations,relation)))
        throw Error('اطلاعات رقیب را بررسی کنید.');
      if (op === 'add') {
        const links=linksForRival(field('address'));
        const name=rival || links[0].label.slice(0,80);
        const previous=(await db.query('SELECT area,relation FROM public.market_sources WHERE rival=$1 LIMIT 1',[name])).rows[0];
        let first;
        for (const link of links) {
          const saved=await db.query('INSERT INTO public.market_sources(url,kind,rival,area,relation) VALUES($1,$2,$3,$4,$5) ON CONFLICT DO NOTHING RETURNING id',
            [link.url,link.kind,name,previous?.area||area||null,previous?.relation||relation||null]);
          if (!saved.rowCount) throw new Error('یکی از این لینک‌ها قبلاً ثبت شده است. لینک تکراری را بردارید.');
          first??=saved.rows[0].id;
        }
        return first;
      }
      const row = (await db.query('SELECT * FROM public.market_sources WHERE id=$1 FOR UPDATE',[field('id')])).rows[0];
      if (!row) throw new Error('منبع پیدا نشد.');
      if (op==='profile' && rival) {
        await db.query('UPDATE public.market_sources SET rival=$1,area=$2,relation=$3 WHERE id=$4 OR rival=$1',
          [rival,area||null,relation||null,row.id]);
        return row.id;
      }
      if (op==='stop') {
        await db.query('UPDATE public.market_sources SET catalog=false,scan_status=NULL,scanned_at=NULL WHERE id=$1',[row.id]);
        return row.id;
      }
      if (image) {
        if (!image.item && !image.price && !Object.keys(image.tags).length) throw Error('اطلاعات مشخصی پیدا نشد. تصویر واضح‌تری انتخاب کنید.');
        await db.query("INSERT INTO public.market_events(source_id,origin,item,price,tags) VALUES($1,'image',$2,$3,$4)",
          [row.id,image.item,image.price,image.tags]);
        return row.id;
      }
      if(op==='candidate') {
        const event=(await db.query("SELECT link FROM public.market_events WHERE source_id=$1 AND id=$2 AND origin='product'",[row.id,field('event')])).rows[0];
        const product=marketLink(event?.link||'');
        if(!product || product.kind!=='web' || product.label!==marketLink(row.url)?.label) throw Error('نشانی کالا معتبر نیست.');
        const inserted=await db.query("INSERT INTO public.market_sources(url,kind,rival,area,relation) VALUES($1,'web',$2,$3,$4) ON CONFLICT DO NOTHING RETURNING id",
          [product.url,rivalName(row),row.area,row.relation]);
        const child=inserted.rows[0]??(await db.query('SELECT id FROM public.market_sources WHERE url=$1',[product.url])).rows[0];
        return child.id;
      }
      if (op === 'observe' && Object.hasOwn(observations,field('note'))) {
        await db.query('UPDATE public.market_sources SET observation=$1,observed_at=now(),observer=app.current_user_id() WHERE id=$2',[field('note'),row.id]);
        await db.query("INSERT INTO public.market_events(source_id,origin,tags) VALUES($1,'note',$2)",[row.id,{note:field('note')}]);
        return row.id;
      }
      const link = marketLink(row.url);
      const tracks = (await db.query(`SELECT t.id FROM public.competitor_tracking t JOIN public.competitor_connectors c USING(seller_id,source)
        WHERE t.source_url=$1 AND t.status<>'removed' AND c.adapter='web_page'`,[row.url])).rows;
      async function verifyMatch(track:string){
        if(field('same')!=='yes')throw Error('مشخصات کالا را بررسی کنید.');
        const changed=await db.query(`UPDATE public.market_sources m SET matched_id=t.id,matched_at=now(),matched_name=p.name,matched_sku=p.sku
          FROM public.competitor_tracking t JOIN public.products p ON p.id=t.product_id AND p.seller_id=t.seller_id
          WHERE m.id=$1 AND t.id=$2 AND m.url=t.source_url AND m.seller_id=t.seller_id AND t.status='active' AND p.is_active`,[row.id,track]);
        if(!changed.rowCount)throw Error('اتصال تغییر کرده است. صفحه را تازه کنید.');
      }
      if(op==='verify'){
        if(tracks.length!==1||tracks[0].id!==field('track'))throw Error('ابتدا اتصال یکتای کالا را بررسی کنید.');
        await verifyMatch(tracks[0].id);
        return row.id;
      }
      if (op === 'remove' && claims.seller_role === 'owner') {
        for (const t of tracks) await setTrackingStatus(db,t.id,'removed');
        await db.query('DELETE FROM public.market_sources WHERE id=$1',[row.id]);
        return null;
      }
      if (!['pair','scan'].includes(op) || !link || link.kind !== 'web' || (op==='pair' && tracks.length)) throw new Error('اتصال کالا ممکن نیست.');
      if (link.url.length>500 || link.label.length>120) throw new Error('لینک کوتاه‌تر صفحه کالا را ثبت کنید.');
      const connectors = await getConnectors(db);
      let source = siteForUrl(connectors,link.url);
      if (!source) {
        const code = ('w_'+link.label.replace(/[^a-z0-9]+/g,'_')).slice(0,31);
        if (connectors.some(c=>c.source===code)) throw new Error('اتصال این سایت خاموش است یا شناسه مشابه دارد. تنظیمات اتصال را بررسی کنید.');
        if (field('permission').length<20) throw new Error('مبنای مجاز بودن بررسی سایت را بنویسید.');
        source = (await addCompetitorSite(db,link.label,link.label,field('permission'))).source;
      }
      if(op==='scan'){
        await db.query('UPDATE public.market_sources SET catalog=true WHERE id=$1',[row.id]);
        return row.id;
      }
      if(!(await db.query('SELECT id FROM public.products WHERE id=$1 AND is_active',[field('product')])).rowCount)
        throw Error('کالای فعال را انتخاب کنید.');
      const saved=await trackProduct(db,field('product'),rivalName(row),source,link.url,null);
      await verifyMatch(saved.tracking_id);
      return row.id;
    });
    redirect(id ? '/competitors?focus='+id+'#sources' : '/competitors#sources');
  });
}
