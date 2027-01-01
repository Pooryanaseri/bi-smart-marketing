'use client';
import { choices } from '@/modules/support/options';
import { useState, useEffect, useRef } from 'react';
import { missed } from './missed-action';
export default function Missed({
  products,
  industry,team,
}: {
  industry: string;team:{person:string;position_key:string;label:string}[];
  products: { id: string; name: string }[];
}) {
  const box = useRef<HTMLDetailsElement>(null);
  useEffect(() => {
    const reveal = () => {
      if (location.hash === '#missed' && box.current) box.current.open = true;
    };
    reveal();
    window.addEventListener('hashchange', reveal);
    return () => window.removeEventListener('hashchange', reveal);
  }, []);
  const [msg,setMsg]=useState('');
  const [pending,setPending]=useState(false);
  const [product,pick]=useState('');
  const [text,type]=useState('');
  const key=useRef('');
  const busy=useRef(false);
  async function submit(e:React.FormEvent<HTMLFormElement>){
    e.preventDefault();
    if(busy.current)return;
    const form=e.currentTarget, data=new FormData(form);
    key.current ||= crypto.randomUUID();
    data.set('entry_key',key.current);
    busy.current=true;setPending(true);
    try{
      const answer=await missed('',data);
      setMsg(answer);
      if(answer.startsWith('ثبت شد')){
        key.current='';form.reset();pick('');type('');
      }else{
        const field=answer.includes('تاریخ')?'date':answer.includes('شماره')?'phone':data.get('product')||data.get('text')?'price':'text';
        const input=form.elements.namedItem(field) as HTMLInputElement;
        const parent=input.closest('details');if(parent)parent.open=true;
        requestAnimationFrame(()=>input.focus());
      }
    }catch{setMsg('پاسخ دریافت نشد. بدون تغییر اطلاعات دوباره ثبت کنید.')}
    finally{busy.current=false;setPending(false)}
  }
  return (
    <>
      <nav style={{ display: 'flex', gap: 10, flexWrap: 'wrap' }}>
        <a
          className="btn btn-primary"
          href="#purchase"
          onClick={() => {
            if (box.current) box.current.open = false;
          }}
        >
          خرید انجام شد
        </a>
        <a
          href="#missed"
          className="btn"
          onClick={() => {
            if (box.current) box.current.open = true;
          }}
        >
          خرید انجام نشد
        </a>
      </nav>
      <details id="missed" className="card card-body" ref={box}>
        <summary>مشتری نخرید؟ ثبت سریع درخواست</summary>
        <form onSubmit={submit} style={{ display: 'grid', gap: 10 }}>
          <fieldset disabled={pending} style={{border:0,padding:0,margin:0,minWidth:0,display:'grid',gap:10}}>
          <small>
            نام و شماره اختیاری‌اند. برای تغییر روش انتخاب کالا، انتخاب یا متن قبلی را پاک کنید. بدون شماره هم ثبت می‌شود. هر تقاضا را یک بار ثبت کنید. اتصال اینترنت لازم
            است.
          </small>
          <label>
            کالا
            <select name="product" value={product} onChange={e=>pick(e.target.value)} disabled={!!text.trim()} style={{ width: '100%' }}>
              <option value="">نوشتن نام یا کالای خارج از فهرست</option>
              {products.map((p) => (
                <option key={p.id} value={p.id}>
                  {p.name}
                </option>
              ))}
            </select>
          </label>
          <input
            name="text" value={text} onChange={e=>type(e.target.value)} disabled={!!product} required={!product}
            placeholder="نام کالا، اگر از فهرست انتخاب نکردید"
            aria-label="نام کالای درخواست‌شده"
            minLength={2}
            maxLength={90}
            autoComplete="off"
          />
          <label>
            قیمت اعلام‌شده به تومان، اختیاری
            <input name="price" inputMode="numeric" />
          </label>
          <label>
            نیاز متقاضی
            <select name="need">
              <option value="">انتخاب کنید</option>
              {choices(industry).need.map((x) => (
                <option key={x}>{x}</option>
              ))}
            </select>
          </label>
          <label>
            توضیح تکمیلی مانع خرید (اختیاری)
            <select name="barrier">
              <option value="">نامعلوم</option>
              {choices(industry, true).barriers.map((x) => (
                <option key={x}>{x}</option>
              ))}
            </select>
          </label>
          <details>
            <summary>اطلاعات پیگیری با اجازه متقاضی</summary><small>با اجازه متقاضی راه تماس را ثبت کنید. بدون راه تماس، تاریخ فقط یادآور مراجعه حضوری است.</small>
            <label>
              نام
              <input name="name" maxLength={80} />
            </label>
            <label>
              همراه
              <input name="phone" type="tel" dir="ltr" maxLength={16} />
            </label>
            <label>
              اینستاگرام
              <input name="handle" dir="ltr" maxLength={31} />
            </label>
            <label>
              روش خرید
              <select name="payment">
                <option value="">نامعلوم</option>
                <option>نقدی</option>
                <option>اقساطی</option>
              </select>
            </label>
            <label>
              بودجه، پیش‌پرداخت و توان قسط به تومان
              <input name="capacity" maxLength={50} />
            </label>
            <label>
              زمان خرید یا ساعت مناسب تماس
              <input name="timing" maxLength={32} placeholder="مثلاً عصر، ساعت ۱۷" />
            </label>
            <label>تاریخ شمسی پیگیری (اختیاری)<input name="date" dir="ltr" placeholder="۱۴۰۵/۱۰/۱۵" maxLength={10}/></label>
            <label>مسئول پیگیری<select name="assignee"><option value="">بدون ارجاع</option>{team.map(t=><option key={t.person} value={t.person}>{t.position_key==='owner'?'مالک':t.position_key==='staff'?'فروشنده':'مربی'} · {t.label}</option>)}</select>
            </label>
            <label>
              مسیر آشنایی
              <select name="source">
                <option value="">نامعلوم</option>
                {choices(industry).channels.map((x) => (
                  <option key={x}>{x}</option>
                ))}
              </select>
            </label>
            <label>
              <input type="checkbox" name="sms_permission" /> متقاضی اجازه دریافت پیامک فروشگاه برای پیگیری و اطلاع‌رسانی را داده است
            </label>
            <small>ثبت شماره مجوز پیامک نیست. اجازه ثبت‌شده توسط فروشنده به تأیید مالک نیاز دارد.</small>
          </details>
          <label>علت اصلی نخریدن<select name="reason" required defaultValue=""><option value="" disabled>انتخاب کنید</option><option value="out_of_stock">موجود نبود</option><option value="too_expensive">گران بود</option><option value="thinking">هنوز مردد است</option><option value="other">سایر</option></select></label>
          <button type="submit" className="btn btn-primary" disabled={pending}>ثبت درخواست بدون خرید</button>
          </fieldset>
          <span role="status">{pending ? 'در حال ثبت…' : msg}</span>
        </form>
      </details>
    </>
  );
}
