import { FilterLink } from '../filter-link';
import { faDateTime, faInt } from '@/lib/format';
import { observations, marketLink, matches } from '@/modules/competitors/watch';
import { AVAILABILITY_FA } from '@/modules/competitors';
import type { history, outcomes, activity } from '@/modules/competitors/history';

const origins:Record<string,string>={image:'برداشت از تصویر',product:'کشف از سایت',forward:'فوروارد',note:'مشاهده فروشگاه',channel:'پست کانال',checked:'قیمت ردیابی‌شده'};
const states:Record<string,string>={positive:'مثبت',negative:'منفی',unknown:'نامشخص',pending:'منتظر مربی',consent:'منتظر مجوز مالک',ready:'آماده اجرا',cancelled:'لغو شده',info:'نیازمند اطلاعات',rejected:'رد شده'};
type Props={
  id:string;offset:number;industry:string;rows:Awaited<ReturnType<typeof history>>;
  results:Awaited<ReturnType<typeof outcomes>>;counts:Awaited<ReturnType<typeof activity>>;
  products:{id:string;name:string;sku:string}[]; candidate:(form:FormData)=>Promise<void>;
};
export default function History({id,offset,industry,rows,results,counts,products,candidate}:Props){
  const url='/competitors?focus='+id+'&offset=';
  return <>
    {counts && <div className="notice">
      <b>همین کالا در فروشگاه شما</b>
      <p>۱۴ روز کامل اخیر در برابر ۱۴ روز قبل · فروش تعدادی {faInt(counts[0].sold)} در برابر {faInt(counts[1].sold)} ·
        درخواست بدون خرید ثبت‌شده {faInt(counts[0].missed)} در برابر {faInt(counts[1].missed)}</p>
      <small>این اعداد فقط رکوردهای ثبت‌شده‌اند و علت تغییر فروش را ثابت نمی‌کنند.</small>
    </div>}
    {!!results.length && <details><summary>پیگیری اقدامات و نتیجه گزارش‌شده</summary>
      {results.map((r,i)=><p key={i}>{r.action} · {states[r.outcome||r.state]||'ثبت شد'} {r.measure}
        {r.cost && <> · هزینه {faInt(r.cost)} تومان</>}{r.revenue && <> · درآمد {faInt(r.revenue)} تومان</>}</p>)}
    </details>}
    {!!rows.length && <details open={offset>0 || rows[0].origin==='product' || rows[0].origin==='image'}>
      <summary>سوابق و کالاهای شناسایی‌شده</summary>
      {rows.slice(0,10).map(r=>{
        const t=r.tags, link=marketLink(r.link||'');
        const hints=r.item && r.origin!=='checked' ? matches(r.item,products,industry):[];
        return <div key={r.id} style={{marginBlock:12,overflowWrap:'anywhere'}}>
          <strong>{origins[r.origin]} · {r.item || observations[t.note] || t.category}</strong> <small>{faDateTime(r.occurred)}</small>
          <div>{[r.price && faInt(r.price)+' تومان', t.category, t.discount && faInt(t.discount)+'٪ تخفیف',t.festival&&'جشنواره',
            t.until&&'تا '+t.until,t.credit&&'اشاره به اقساط',t.shipping&&'ارسال رایگان',t.gift&&'هدیه',t.soldOut&&'ناموجود',
            t.availability && AVAILABILITY_FA[t.availability]].filter(Boolean).join(' · ')}</div>
          {r.origin!=='checked' && r.origin!=='note' && <small>نیازمند بررسی · خارج از مقایسه خودکار قیمت</small>}
          {link && <a href={link.kind==='telegram'?r.link:link.url} rel="noreferrer nofollow" target="_blank"> · مشاهده اصل</a>}
          {!!hints.length && <p>گزینه‌های مشابه فروشگاه · {hints.map(p=>p.name+' ('+p.sku+')').join('، ')}</p>}
          {r.origin==='product' && link?.kind==='web' && <form action={candidate}>
            <input type="hidden" name="id" value={id}/><input type="hidden" name="event" value={r.id}/>
            <button className="btn">بررسی و اتصال این کالا</button></form>}
        </div>;
      })}
      {offset>0 && <FilterLink href={url+(offset-10)+'#sources'}>جدیدتر</FilterLink>}
      {rows.length>10 && <FilterLink href={url+(offset+10)+'#sources'}> قدیمی‌تر</FilterLink>}
    </details>}
  </>;
}
