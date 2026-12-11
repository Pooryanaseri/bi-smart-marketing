'use client';
import { useState } from 'react';
type Item={id:string;name:string;sale_price:number};
type Plan={active:boolean;pct:number;days:number;packages:{id:string}[][]};
export function PlanForm({plan,products,metrics,save}:{plan:Plan|null;products:Item[];metrics:{cap:number;average:number};save:(data:FormData)=>Promise<void>}) {
  const [pct,setPct]=useState(String(plan?.pct??Math.min(5,metrics.cap)));
  const fmt=(n:number)=>Math.round(n).toLocaleString('fa-IR');
  return <form action={save} style={{display:'grid',gap:12}}>
    <label>درصد تخفیف خرید یا بسته <input required name="pct" type="number" step="1" min="1" max={Math.min(99,metrics.cap)} value={pct} onChange={e=>setPct(e.target.value)}/></label>
    <label>مهلت استفاده (روز) <input required type="number" name="days" min="1" max="90" defaultValue={plan?.days??7}/></label>
    {[0,1,2].map(n=><label key={n}>بسته {fmt(n+1)} · از هر کالای انتخابی یک عدد
      <select multiple name={'group'+n} defaultValue={plan?.packages[n]?.map(i=>i.id)??[]}>
        {products.filter(p=>p.sale_price>0).map(p=><option key={p.id} value={p.id}>{p.name} · {fmt(p.sale_price)} تومان</option>)}</select></label>)}
    <p>هزینه تخفیف برای هر کد مصرف‌شده با میانگین فاکتور ۹۰ روز اخیر: {metrics.average>0?fmt(metrics.average*Number(pct)/100)+' تومان':'داده کافی نیست'}. هزینه واقعی به مبلغ خرید و تعداد هدیه‌های مصرف‌شده بستگی دارد. هزینه پیامک جداست.</p>
    <label><input type="checkbox" name="active" defaultChecked={plan?.active}/> فعال‌سازی دعوت و هدیه سالانه</label>
    <button className="btn btn-primary">ذخیره تنظیمات مالک</button>
  </form>;
}
