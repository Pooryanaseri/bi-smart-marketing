'use client';
import { choices } from '@/modules/support/options';
import { useActionState, useEffect, useRef } from 'react';
import { missed } from './missed-action';
export default function Missed({
  products,
  industry,
}: {
  industry: string;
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
  const [msg, action, pending] = useActionState(missed, '');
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
        <form action={action} style={{ display: 'grid', gap: 10 }}>
          <small>
            نام و شماره اختیاری‌اند. بدون شماره هم ثبت می‌شود. هر تقاضا را یک بار ثبت کنید. اتصال اینترنت لازم
            است.
          </small>
          <label>
            کالا
            <select name="product" defaultValue="" style={{ width: '100%' }}>
              <option value="">نوشتن نام یا کالای خارج از فهرست</option>
              {products.map((p) => (
                <option key={p.id} value={p.id}>
                  {p.name}
                </option>
              ))}
            </select>
          </label>
          <input
            name="text"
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
            مانع اصلی از زبان متقاضی
            <select name="barrier">
              <option value="">نامعلوم</option>
              {choices(industry, true).barriers.map((x) => (
                <option key={x}>{x}</option>
              ))}
            </select>
          </label>
          <details>
            <summary>اطلاعات پیگیری با اجازه متقاضی</summary>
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
              <input name="timing" maxLength={32} />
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
          <div style={{ display: 'flex', flexWrap: 'wrap', gap: 8 }}>
            {Object.entries({
              out_of_stock: 'موجود نبود',
              too_expensive: 'گران بود',
              thinking: 'هنوز مردد است',
              other: 'سایر',
            }).map(([v, s]) => (
              <button type="submit" key={v} disabled={pending} className="btn" name="reason" value={v}>
                {s}
              </button>
            ))}
          </div>
          <small>انتخاب دلیل درخواست را ذخیره می‌کند. اگر مانع دیگری ثبت کردید، «سایر» را بزنید.</small>
          <span role="status">{pending ? 'در حال ثبت…' : msg}</span>
        </form>
      </details>
    </>
  );
}
