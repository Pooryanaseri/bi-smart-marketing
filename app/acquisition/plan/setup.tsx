'use client';
import { useState } from 'react';
import { faInt, faToman } from '@/lib/format';
import { targets, allocation, integer, type Inputs } from '@/lib/acquisition-plan';
import type { AcquisitionRow } from '@/modules/acquisition';
import { planAction } from './actions';
import css from './plan.module.css';

export function Setup({
  day,
  anchor,
  sales,
  profit,
  base,
  rows,
  labels,
  channels,
  initial,
  defaultAudience,
}: {
  day: string;
  anchor: string;
  sales: number | null;
  profit: number | null;
  base: Inputs;
  rows: AcquisitionRow[];
  labels: Record<string, string>;
  channels: readonly string[];
  initial: string;
  defaultAudience: string;
}) {
  const names: Record<keyof Inputs, string> = {
    revenue: 'سهم جذب از فروش باقی‌مانده',
    profit: 'حداقل سود خالص مورد انتظار',
    duration: 'مدت جذب · ۱ تا ۹۰ روز',
    ticket: 'میانگین مبلغ خرید اول',
    unit: 'سود هر خرید قبل از جذب و ریسک',
    risk: 'هزینه اعتبار و ریسک هر خرید',
    budget: 'کل بودجه جذب دوره',
    contact: 'درصد مخاطبانی که استعلام می‌کنند',
    convert: 'درصد استعلام‌ها که خرید می‌کنند',
  };
  const [values, set] = useState<Record<string, string>>(
    Object.fromEntries(Object.entries(base).map(([k, v]) => [k, v < 0 ? '' : String(v)])),
  );
  const [share, setShare] = useState('');
  const fraction = integer(share, 100);
  const numbers = Object.fromEntries(Object.entries(values).map(([k, v]) => [k, integer(v) ?? -1])) as Inputs;
  const t = targets(numbers),
    alloc = allocation(rows, Math.max(0, numbers.budget));
  const [channel, select] = useState(initial);
  const [audience, describe] = useState(defaultAudience);
  const [benefit, change] = useState('مقایسه دو گزینه متناسب با بودجه شما');
  const [offer, write] = useState(
    'بودجه و نیازتان را بگویید تا دو گزینه موجود را با قیمت نهایی مقایسه کنیم.',
  );
  const [alternative, edit] = useState(
    'برای انتخاب راحت‌تر، دو گزینه موجود را با قیمت نهایی کنار هم ببینید. بودجه و نیازتان را بگویید.',
  );
  const acceptable =
    t &&
    audience.trim().length >= 3 &&
    offer.trim().length >= 3 &&
    alternative.trim().length >= 3 &&
    offer.trim() !== alternative.trim();
  const typical = rows.find((x) => x.channel === channel)?.cac;
  return (
    <form action={planAction} className="card card-body" id="setup">
      <input type="hidden" name="op" value="start" />
      <input type="hidden" name="day" value={day} />
      <input type="hidden" name="anchor" value={anchor} />
      <h2>۱. چه سهمی از هدف با مشتری تازه تأمین شود؟</h2>
      {(!!sales || !!profit) && (
        <div className={css.tile}>
          <label>
            جایگزینی اختیاری برآورد با درصد دلخواه از کل مانده هدف
            <input inputMode="numeric" value={share} onChange={(e) => setShare(e.target.value)} />
          </label>
          <button
            className="btn"
            type="button"
            disabled={!fraction}
            onClick={() =>
              set({
                ...values,
                revenue: String(Math.ceil(((sales ?? 0) * fraction!) / 100)),
                profit: String(Math.ceil(((profit ?? 0) * fraction!) / 100)),
              })
            }
          >
            انتقال سهم به هدف فروش و سود
          </button>
        </div>
      )}
      <p>
        مبلغ‌ها به تومان است. سهم فروش و سود را خودتان تعیین کنید. هزینه زمان، محتوا و پاداش را یک بار در
        بودجه بگذارید. در فروش اقساطی، هزینه خواب پول و ریسک وصول را جداگانه وارد کنید.
      </p>
      <div className={css.grid}>
        {Object.entries(names).map(([k, label]) => (
          <label key={k}>
            {label}
            <input
              inputMode="numeric"
              name={k}
              required
              value={values[k]}
              onChange={(e) => set({ ...values, [k]: e.target.value })}
            />
          </label>
        ))}
      </div>
      <small>
        برآورد اولیه برای مدت باقی‌مانده هدف است. اگر مدت یا کانال را تغییر دادید، مبلغ‌ها و نرخ‌ها را بازبینی
        کنید. هزینه ریسک را برای فروش نقدی بدون ریسک صفر بگذارید. درصدها را عدد صحیح از ۱ تا ۱۰۰ وارد کنید.
        سود هر خرید باید از هزینه اعتبار بیشتر باشد.
      </small>
      <section aria-live="polite" className={css.hero}>
        {t ? (
          <>
            <b>
              {faInt(t.reach)} مخاطب ← {faInt(t.leads)} استعلام ← {faInt(t.buyers)} مشتری جدید
            </b>
            <span>
              سقف متوسط هزینه جذب هر نفر {faToman(t.cap)} · سود برآوردی پس از مصرف کل بودجه {faToman(t.net)}
            </span>
            <span>
              روزانه حدود {faInt(Math.ceil(t.reach / numbers.duration))} مخاطب و{' '}
              {faInt(Math.ceil(t.leads / numbers.duration))} استعلام
            </span>
          </>
        ) : (
          <span>حداقل یک هدف مثبت و فرض‌های معتبر برای محاسبه لازم است.</span>
        )}
      </section>
      <h2>۲. تمرکز تبلیغ و تقسیم بودجه</h2>
      <label>
        کانال اصلی
        <select name="channel" value={channel} onChange={(e) => select(e.target.value)}>
          {channels.map((c) => (
            <option key={c} value={c}>
              {labels[c]}
            </option>
          ))}
        </select>
      </label>
      {typical != null && t && (
        <p>
          هزینه جذب قبلی {faToman(typical)} است.{' '}
          {typical > t.cap
            ? 'از سقف برنامه بیشتر است. پیش از هزینه، هدف یا کانال را بازبینی کنید.'
            : 'در سقف فرضی برنامه می‌گنجد.'}
        </p>
      )}
      {alloc.split.map((s) => (
        <div key={s.channel}>
          {labels[s.channel]} · حداکثر {faToman(s.amount)} برای آزمایش
        </div>
      ))}
      <p>
        ذخیره تخصیص‌نیافته {faToman(alloc.reserve)}.{' '}
        {alloc.split.length
          ? 'وزن هر کانال از بازگشت هزینه تا امروز و تعداد مشتری به دست می‌آید. حداقل ۲۰٪ ذخیره و حداکثر ۶۰٪ برای یک کانال در نظر گرفته می‌شود.'
          : 'شواهد کافی برای تقسیم بودجه نداریم. ابتدا یک آزمایش کوچک و محدود طراحی کنید.'}
      </p>
      <h2>۳. پیشنهاد فروش و دو شیوه پاسخ</h2>
      <label>
        مخاطب و نیاز او
        <input
          name="audience"
          value={audience}
          onChange={(e) => describe(e.target.value)}
          maxLength={180}
          required
        />
      </label>
      <label>
        مزیت قابل اثبات
        <input value={benefit} onChange={(e) => change(e.target.value)} maxLength={90} />
      </label>
      <button
        type="button"
        className="btn"
        onClick={() => {
          write(
            ('برای ' + audience + '، ' + benefit + ' را پیشنهاد می‌کنیم. برای جزئیات بپرسید.').slice(0, 240),
          );
          edit((benefit + ' برای ' + audience + '. چه ویژگی برای شما مهم‌تر است؟').slice(0, 240));
        }}
      >
        بازنویسی هر دو پاسخ با این مزیت
      </button>
      <div className={css.grid}>
        <label>
          الف · پاسخ معمول
          <textarea
            name="offer"
            value={offer}
            onChange={(e) => write(e.target.value)}
            required
            maxLength={240}
          />
        </label>
        <label>
          ب · پاسخ جایگزین
          <textarea
            name="alternative"
            value={alternative}
            onChange={(e) => edit(e.target.value)}
            required
            maxLength={240}
          />
        </label>
      </div>
      <p>
        فقط بیان پیشنهاد را تغییر دهید. کالا، قیمت، زمان پاسخ و شرایط دو گروه یکسان باشد. اطلاعات شخصی وارد
        نکنید. پاسخ‌ها پس از شروع ثابت می‌مانند. هیچ پیامی خودکار ارسال نمی‌شود.
      </p>
      <button className="btn btn-primary" disabled={!acceptable}>
        شروع برنامه از امروز
      </button>
    </form>
  );
}
