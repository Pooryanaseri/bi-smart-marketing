'use client';
import { useActionState, useEffect, useRef } from 'react';
import { missed } from './missed-action';
export default function Missed({ products }: { products: { id: string; name: string }[] }) {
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
    <details id="missed" className="card card-body" ref={box}>
      <summary>مشتری نخرید؟ ثبت سریع درخواست</summary>
      <form action={action} style={{ display: 'grid', gap: 10 }}>
        <small>بدون شماره و نام مشتری · هر تقاضا را یک بار ثبت کنید. اتصال اینترنت لازم است.</small>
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
        <small>با انتخاب دلیل، درخواست ثبت می‌شود.</small>
        <span role="status">{pending ? 'در حال ثبت…' : msg}</span>
      </form>
    </details>
  );
}
