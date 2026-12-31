'use server';
import { redirect } from 'next/navigation';
import { getSessionClaims } from '@/lib/auth';
import { guarded } from '@/lib/flash';
import { withTenant } from '@/lib/db';
import { mayPrepare } from '@/modules/team';
import { marketLink, observations } from '@/modules/competitors/watch';
import { addCompetitorSite, getConnectors, siteForUrl, trackProduct, setTrackingStatus } from '@/modules/competitors';

export async function changeSource(store: string, op: string, form: FormData) {
  await guarded(async () => {
    const claims = await getSessionClaims('/competitors');
    if (!claims || claims.seller_id !== store) throw new Error('فروشگاه تغییر کرده است. صفحه را تازه کنید.');
    const field = (name:string) => String(form.get(name) ?? '').trim();
    const id = await withTenant(claims, async db => {
      if (!await mayPrepare(db,claims.seller_role)) throw new Error('اجازه ثبت منبع ندارید.');
      if (op === 'add') {
        const link = marketLink(field('address'));
        if (!link) throw new Error('نشانی عمومی سایت، کانال تلگرام یا صفحه اینستاگرام را وارد کنید.');
        const saved = await db.query('INSERT INTO public.market_sources(url,kind) VALUES($1,$2) ON CONFLICT DO NOTHING RETURNING id',[link.url,link.kind]);
        if (!saved.rowCount) throw new Error('این نشانی قبلاً ثبت شده است.');
        return saved.rows[0].id;
      }
      const row = (await db.query('SELECT id,url FROM public.market_sources WHERE id=$1 FOR UPDATE',[field('id')])).rows[0];
      if (!row) throw new Error('منبع پیدا نشد.');
      if (op === 'observe' && Object.hasOwn(observations,field('note'))) {
        await db.query('UPDATE public.market_sources SET observation=$1,observed_at=now(),observer=app.current_user_id() WHERE id=$2',[field('note'),row.id]);
        return row.id;
      }
      const link = marketLink(row.url);
      const tracks = (await db.query(`SELECT t.id FROM public.competitor_tracking t JOIN public.competitor_connectors c USING(seller_id,source)
        WHERE t.source_url=$1 AND t.status<>'removed' AND c.adapter='web_page'`,[row.url])).rows;
      if (op === 'remove' && claims.seller_role === 'owner') {
        for (const t of tracks) await setTrackingStatus(db,t.id,'removed');
        await db.query('DELETE FROM public.market_sources WHERE id=$1',[row.id]);
        return null;
      }
      if (op !== 'pair' || !link || link.kind !== 'web' || tracks.length) throw new Error('اتصال کالا ممکن نیست.');
      if (link.url.length>500 || link.label.length>120) throw new Error('لینک کوتاه‌تر صفحه کالا را ثبت کنید.');
      const connectors = await getConnectors(db);
      let source = siteForUrl(connectors,link.url);
      if (!source) {
        const code = ('w_'+link.label.replace(/[^a-z0-9]+/g,'_')).slice(0,31);
        if (connectors.some(c=>c.source===code)) throw new Error('اتصال این سایت خاموش است یا شناسه مشابه دارد. تنظیمات اتصال را بررسی کنید.');
        if (field('permission').length<20) throw new Error('مبنای مجاز بودن بررسی سایت را بنویسید.');
        source = (await addCompetitorSite(db,link.label,link.label,field('permission'))).source;
      }
      await trackProduct(db,field('product'),link.label,source,link.url,null);
      return row.id;
    });
    redirect(id ? '/competitors?focus='+id+'#sources' : '/competitors#sources');
  });
}
