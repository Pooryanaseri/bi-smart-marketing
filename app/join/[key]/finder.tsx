'use client';
import { useVisit } from './visit';
import { useState } from 'react';
import { type Item, type Landing, tools, money, suggestions, split } from '@/modules/hub/guide';
import css from './join.module.css';
const fa = (n: number) => n.toLocaleString('fa-IR');
export function Finder({
  items,
  landing,
  code,
  submit,
}: {
  items: Item[];
  landing: Landing;
  code: string;
  submit: (f: FormData) => Promise<void>;
}) {
  const visit = useVisit();
  const [budget, set] = useState(''),
    [query, search] = useState(''),
    [advance, pay] = useState(''),
    [months, term] = useState('6'),
    [selected, choose] = useState(''),
    [compare, pick] = useState<string[]>([]),
    [step, more] = useState(12);
  const { tool } = landing;
  const n = money(budget),
    invalid = budget.trim() !== '' && (!n || n < 1);
  const result = invalid ? [] : suggestions(items, n, query);
  if (landing.focus && !budget && !query) {
    const index = result.findIndex((x) => x.id === landing.focus && x.in_stock);
    if (index > 0) result.unshift(...result.splice(index, 1));
  }
  const splitMode = tool === 'split';
  const gift = tool === 'gift';
  const compared = result.filter((x) => compare.includes(x.id));
  return (
    <section className={css.box}>
      <h2>{tools[tool]}</h2>
      {tool === 'size' && (
        <details open>
          <summary>اندازه را چطور بگیرم؟</summary>
          <p>
            برای انگشتر و النگوی گرد، قطر داخلی یک نمونه راحت را از وسط به میلی‌متر اندازه بگیر. برای لباس،
            عرض و طول لباسی را که خوب می‌نشیند در حالت صاف اندازه بگیر. برای کفش، طول هر دو پا را بسنج و عدد
            بزرگ‌تر را ملاک بگیر. پیش از خرید با جدول همان مدل تطبیق بده.
          </p>
        </details>
      )}
      {gift && (
        <p>
          از یک علاقه شروع کن. چه چیزی را همیشه همراه خودش دارد؟ نامش را جست‌وجو کن و سقف بودجه‌ات را بگو.
        </p>
      )}
      <label>
        جست‌وجوی کالا یا دسته
        <input
          value={query}
          onChange={(e) => {
            search(e.target.value);
            pick([]);
          }}
          placeholder="چه چیزی مد نظرته؟"
        />
      </label>
      <label>
        حداکثر بودجه به تومان
        <input
          inputMode="numeric"
          value={budget}
          onChange={(e) => {
            set(e.target.value);
            pick([]);
          }}
          placeholder="اختیاری"
        />
      </label>
      {invalid && <p role="alert">مبلغ مثبت و کامل وارد کن.</p>}
      {splitMode && (
        <>
          <label>
            پیش‌پرداخت فرضی به تومان
            <input value={advance} onChange={(e) => pay(e.target.value)} inputMode="numeric" />
          </label>
          <label>
            تعداد ماه‌
            <input value={months} onChange={(e) => term(e.target.value)} inputMode="numeric" />
          </label>
          <small>تقسیم ساده قیمت، بدون کارمزد و سود. شرایط فروش اقساطی را مستقیماً از فروشگاه بپرس.</small>
        </>
      )}
      {tool === 'compare' && (
        <p role="status">
          {compared.length === 2
            ? compared.map((x) => x.name).join(' و ') +
              ' · اختلاف قیمت ' +
              fa(Math.abs(compared[0].price - compared[1].price)) +
              ' تومان'
            : 'برای مقایسه، دو گزینه را انتخاب کن.'}
        </p>
      )}
      <p aria-live="polite">
        {result.length
          ? fa(result.length) + ' گزینه موجود'
          : 'گزینه موجود پیدا نشد. جست‌وجو یا مبلغ را تغییر بده.'}
      </p>
      {result.slice(0, step).map((x) => {
        const estimate = split(x.price, advance.trim() ? (money(advance) ?? -1) : 0, money(months) ?? 0);
        return (
          <article key={x.id}>
            <strong>{x.name}</strong>
            <p>{fa(x.price)} تومان</p>
            {splitMode && (
              <p>
                {estimate
                  ? 'هر ماه حدود ' +
                    fa(estimate.each) +
                    ' تومان' +
                    (estimate.extra ? ' و ' + fa(estimate.extra) + ' تومان باقیمانده در کل' : '')
                  : 'پیش‌پرداخت کمتر از قیمت و مدت بین ۱ تا ۳۶ ماه باشد.'}
              </p>
            )}
            {tool === 'compare' && (
              <label>
                <input
                  type="checkbox"
                  checked={compare.includes(x.id)}
                  disabled={compare.length === 2 && !compare.includes(x.id)}
                  onChange={(e) =>
                    pick(e.target.checked ? [...compare, x.id] : compare.filter((id) => id !== x.id))
                  }
                />
                مقایسه
              </label>
            )}
            <button aria-expanded={selected === x.id} onClick={() => choose(selected === x.id ? '' : x.id)}>
              درخواست راهنمایی برای این کالا
            </button>
            {selected === x.id && (
              <form action={submit} onFocus={visit.open}>
                <input type="hidden" name="token" value={visit.token} />
                <input type="hidden" name="key" value={code} />
                <input type="hidden" name="page" value={landing.id} />
                <input type="hidden" name="product" value={x.id} />
                <label>
                  نام اختیاری
                  <input name="name" maxLength={70} />
                </label>
                <label>
                  شماره همراه
                  <input name="phone" type="tel" inputMode="tel" required maxLength={18} dir="ltr" />
                </label>
                <label>
                  <input name="ok" type="checkbox" required />
                  با تماس فروشگاه درباره این درخواست موافقم.
                </label>
                <label>
                  <input name="sms" type="checkbox" />
                  خبرهای فروشگاه را هم با پیامک می‌خواهم. این گزینه اختیاری است.
                </label>
                <button>درخواست تماس</button>
              </form>
            )}
          </article>
        );
      })}
      {step < result.length && <button onClick={() => more(step + 12)}>نمایش بیشتر</button>}
    </section>
  );
}
