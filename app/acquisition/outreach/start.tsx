'use client';
import { offer } from '@/modules/hub/commerce';
import { integer } from '@/lib/acquisition-plan';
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
  host,
  days,
  average,
  focus,
}: {
  products: Product[];
  product: string;
  initial: Issue;
  channel: Route;
  city: string;
  peer: string;
  host?: { label: string; id: string };
  days?: number;
  average: number;
  focus: string;
}) {
  const [id, select] = useState(product),
    [issue, set] = useState(initial),
    [route, pick] = useState(channel);
  const p = products.find((x) => x.id === id) ?? products[0];
  const [town, locate] = useState(city),
    [pct, commission] = useState('0'),
    [amount, reward] = useState(''),
    [cap, limit] = useState('5');
  const [place, interest] = locations(p.category + ' ' + p.name);
  const deal = offer(p, products, average, issue);
  const copy = draft(issue, p, products, 'instagram', focus);
  return (
    <form action={save}>
      {host && <input type="hidden" name="host" value={host.id} />}
      <input type="hidden" name="op" value="create" />
      <label>
        کالای قابل عرضه
        <select
          name="product"
          value={p.id}
          onChange={(e) => {
            select(e.target.value);
            reward('');
            limit('5');
          }}
        >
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
        <select name="route" disabled={!!host} value={route} onChange={(e) => pick(e.target.value as Route)}>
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
      <details>
        <summary>پیدا کردن میزبان خارج از کیمیا</summary>
        <label>
          شهر یا محله عمومی
          <input value={town} maxLength={60} onChange={(e) => locate(e.target.value)} />
        </label>
        <p>با انتخاب هر گزینه، جست‌وجو در نقشه گوگل باز می‌شود. فقط عبارت صنف و محله را وارد کن.</p>
        {town.trim() &&
          place.split(' یا ').map((q) => (
            <a
              key={q}
              className="btn"
              target="_blank"
              rel="noopener noreferrer"
              href={
                'https://www.google.com/maps/search/?api=1&query=' + encodeURIComponent(q + ' ' + town.trim())
              }
            >
              {q}
            </a>
          ))}
        <p>
          جایی را انتخاب کن که مخاطب مشترک دارد، رقیب مستقیم نیست و مسئول آن اجازه معرفی داده است. نامش را در
          ادامه وارد کن.
        </p>
      </details>
      <label>
        نام محل یا صفحه برای گزارش خصوصی
        <input
          name="outlet"
          readOnly={!!host}
          defaultValue={host?.label}
          required
          minLength={2}
          maxLength={80}
          placeholder="مثلاً میز پذیرش نمایشگاه بهاره"
        />
      </label>
      <label>
        ماندن اثر هر درخواست در گزارش خرید
        <select name="days" defaultValue={days ?? 14}>
          {[7, 14, 30].map((x) => (
            <option value={x} key={x}>
              {x.toLocaleString('fa-IR')} روز
            </option>
          ))}
        </select>
      </label>
      <p>{deal.text}</p>
      {focus && <p>{focus}</p>}
      <label>
        مناسبت یا کاربرد مشخص، اختیاری
        <input name="occasion" maxLength={45} placeholder="مثلاً هدیه سالگرد ازدواج" />
      </label>
      <details>
        <summary>افزودن هدیه مشتری و سهم همکار خارج از شبکه</summary>
        <p>
          برای معرفی خودت سهم را صفر بگذار. اگر همکار عضو کیمیاست از پیشنهاد دوطرفه استفاده کن و برای یک معرفی
          دو پاداش نساز.
        </p>
        {deal.gift > 0 ? (
          <>
            <p>
              برای آزمون محدود، حداکثر یک‌دهمِ رقم کوچک‌تر میان حاشیه کالا و میانگین سود خرید · پیش از تأیید
              هزینه‌های دیگر را بررسی کن.
            </p>
            <button
              type="button"
              onClick={() => {
                reward(String(deal.gift));
                limit(String(deal.cap));
              }}
            >
              درج پیشنهاد {deal.gift.toLocaleString('fa-IR')} تومان برای {deal.cap.toLocaleString('fa-IR')}{' '}
              نفر
            </button>
          </>
        ) : (
          <p>با شرایط فعلی، معرفی بدون هدیه پیشنهاد می‌شود.</p>
        )}
        <label>
          اعتبار کیف پول خرید اول، تومان
          <input inputMode="numeric" name="amount" value={amount} onChange={(e) => reward(e.target.value)} />
        </label>
        <label>
          حداکثر دریافت هدیه، ۱ تا ۱۰۰
          <input
            type="number"
            min="1"
            max="100"
            name="cap"
            value={cap}
            onChange={(e) => limit(e.target.value)}
          />
        </label>
        <label>
          سهم توافق‌شده همکار از سود مثبت، ۰ تا ۵۰ درصد
          <input
            name="pct"
            type="number"
            min={0}
            max={50}
            value={pct}
            onChange={(e) => commission(e.target.value)}
          />
        </label>
        <p>
          سقف اعتبار هدیه‌ها {((integer(amount, 1e10) ?? 0) * Number(cap)).toLocaleString('fa-IR')} تومان،
          به‌علاوه سهم همکار از خریدهای ۳۰ روز پس از دریافت هدیه. اعتبار هر هدیه به اندازه بازه انتخابی از
          زمان دریافت است. پرداخت سهم دستی است.
        </p>
        <label>
          <input key={JSON.stringify([p.id, amount, cap, route, pct])} type="checkbox" name="confirm" /> مبلغ
          و سقف هدیه و توافق احتمالی با همکار را تأیید می‌کنم.
        </label>
      </details>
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
