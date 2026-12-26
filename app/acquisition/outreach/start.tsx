'use client';
import { useState } from 'react';
import { strategies, draft, type Issue } from '@/modules/studio/brief';
import type { Product } from '@/modules/studio/copy';
import { locations, outlets, type Route } from '@/modules/hub/routes';
import { save } from './actions';
export function Start({
  products,
  product,
  initial,
  channel,
  city,
  peer,
}: {
  products: Product[];
  product: string;
  initial: Issue;
  channel: Route;
  city: string;
  peer: string;
}) {
  const [id, select] = useState(product),
    [issue, set] = useState(initial),
    [route, pick] = useState(channel);
  const p = products.find((x) => x.id === id) ?? products[0];
  const [place, interest] = locations(p.category + ' ' + p.name);
  const copy = draft(issue, p, products, 'instagram', '');
  return (
    <form action={save}>
      <input type="hidden" name="op" value="create" />
      <label>
        کالای قابل عرضه
        <select name="product" value={p.id} onChange={(e) => select(e.target.value)}>
          {products.map((x) => (
            <option key={x.id} value={x.id}>
              {x.name} · {x.price.toLocaleString('fa-IR')} تومان
            </option>
          ))}
        </select>
      </label>
      <label>
        هدف محتوا
        <select name="issue" value={issue} onChange={(e) => set(e.target.value as Issue)}>
          {Object.entries(strategies).map(([k, v]) => (
            <option key={k} value={k}>
              {v[0]}
            </option>
          ))}
        </select>
      </label>
      <label>
        مسیر دسترسی به مخاطب تازه
        <select name="route" value={route} onChange={(e) => pick(e.target.value as Route)}>
          {Object.entries(outlets).map(([k, v]) => (
            <option key={k} value={k}>
              {v[0]}
            </option>
          ))}
        </select>
      </label>
      <p>
        {route === 'partner' && peer
          ? 'همکار پیشنهادی برای مذاکره · ' + peer
          : 'محل پیشنهادی برای جستجو · ' + place}
        {city ? ' در ' + city : ''} · {interest}
      </p>
      <p>{outlets[route][2]}</p>
      <label>
        نام محل یا صفحه برای گزارش خصوصی
        <input
          name="outlet"
          required
          minLength={2}
          maxLength={80}
          placeholder="مثلاً میز پذیرش نمایشگاه بهاره"
        />
      </label>
      <label>
        ماندن اثر هر درخواست در گزارش خرید
        <select name="days" defaultValue="14">
          {[7, 14, 30].map((x) => (
            <option value={x} key={x}>
              {x.toLocaleString('fa-IR')} روز
            </option>
          ))}
        </select>
      </label>
      <details>
        <summary>پیش‌نمایش دو عنوان و معیار موفقیت</summary>
        <p>الف · {copy?.title}</p>
        <p>ب · {copy?.alternate}</p>
        <p>{strategies[issue][2]}</p>
        <p>کیمیا هر بازدید را به یکی از دو عنوان می‌فرستد. پیوند هر محل را جدا نگه دار.</p>
      </details>
      <button>ساخت صفحه عمومی و پیوند آزمایش</button>
      <small>این کار پیام ارسال نمی‌کند و هزینه‌ای ایجاد نمی‌کند.</small>
    </form>
  );
}
