import Link from 'next/link';
import { faInt, faDate } from '@/lib/format';
import { arm, designs, type Impact } from '@/lib/growth-impact';
import type { Cause } from '@/lib/growth-causes';
import { work } from '@/lib/growth-target';
import { plusDays } from '@/lib/coaching.mjs';
import type { Plan } from '@/modules/coaching';
import type { Linked } from '@/modules/coaching/target-data';
import css from './growth.module.css';

const grades = ['شواهد ناکافی یا مخالف', 'یک نشانه', 'چند نشانه همسو', 'افت و کسری همان کالا'];
export function Reasons({ roots, date }: { roots: Cause[]; date: string }) {
  const top = roots[0];
  return (
    <section className={'card card-body ' + css.group} id="why">
      <h2>علت‌های احتمالی افت فروش و سود</h2>
      <small>
        هفت روز کامل تا {faDate(plusDays(date, -1))} در مقایسه با هفت روز قبل از آن. ترتیب فرضیه‌ها برای بررسی
        است و احتمال آماری نیست.
      </small>
      {top?.strength ? (
        <p className={css.tip}>
          اول بررسی کن · {top.title} — {top.test}
        </p>
      ) : (
        <p>با شواهد فعلی نمی‌توان علت مشخصی را ترجیح داد.</p>
      )}
      {roots.map((r) => (
        <details key={r.id}>
          <summary>
            {r.title} · {grades[r.strength]}
          </summary>
          <p>مشاهده · {r.support}</p>
          {!!r.priority && (
            <p>
              اولویت بررسی {faInt(r.priority)} از ۱۰۰ · مقیاس مبلغ درگیر {faInt(r.exposure!)} تومان
              {r.potential != null && ' · معادل تقریبی سود ' + faInt(r.potential) + ' تومان'} · زمان بررسی
              حدود {faInt(r.effort!)} دقیقه. این اعداد تقریبی و هم‌پوشان‌اند. بزرگی تغییر، شواهد، امکان کنترل
              و زمان بررسی در رتبه اثر دارند. مبلغ قابل بازیابی قطعی نیست.
            </p>
          )}
          <p>چه چیزی این برداشت را ضعیف می‌کند؟ {r.against}</p>
          {r.path ? (
            <ol>
              {r.path.map((v, i) => (
                <li key={i}>{v}</li>
              ))}
            </ol>
          ) : (
            <p>آزمون پیشنهادی · {r.test}</p>
          )}
          <Link href={r.href}>بررسی داده‌ها ←</Link>
        </details>
      ))}
    </section>
  );
}

export function Evidence({
  a,
  result,
  today,
  updated,
}: {
  a: Plan;
  result?: { impact?: Impact; linked?: Linked[]; progress?: number[] };
  today?: string;
  updated?: Cause;
}) {
  const x = a.experiment,
    r = result?.impact;
  const until = x ? plusDays(x.start, 27) : '';
  return (
    <div className={css.group}>
      {a.bundle?.map((row, i) => (
        <div key={row.key} className={css.tile}>
          <b>
            {work[row.key].title} · {faInt((result?.progress ?? a.progress)?.[i] ?? 0)} از {faInt(row.count)}{' '}
            {work[row.key].unit}
          </b>
          <p>
            سهم برنامه از درآمد لازم {faInt(row.assigned)} و سود احتمالی {faInt(row.economic ?? row.profit)}{' '}
            تومان
          </p>
          <Link href={work[row.key].href}>اجرای این بخش ←</Link>
        </div>
      ))}
      {a.origin && (
        <details>
          <summary>فرضیه شروع · {a.origin.title}</summary>
          <p>
            {a.origin.support} · {a.origin.against}
          </p>
          <p>{a.origin.test}</p>
          <p>
            {updated
              ? 'شاهد تازه · ' + updated.support + ' · ' + updated.against
              : 'شاهد تازه برای مقایسه همین فرضیه در دسترس نیست.'}
          </p>
        </details>
      )}
      {x && (
        <div className={css.tip}>
          <b>{today ? 'برنامه امروز · ' + arm(x, today) : 'تقویم مقایسه'}</b>
          <p>
            {faDate(x.start)} تا {faDate(until)} · در روزهای روش تازه فقط تغییر توافق‌شده را اعمال کن. در
            روزهای دیگر، خدمت عادی را ادامه بده. نوبت‌های الزامی مشتریان را عقب نینداز.
          </p>
          <p>
            {designs[x.design ?? 'volume']} · گزارش روزانه مدیر از هر دو روش{' '}
            {faInt(
              Object.keys(
                x.log ??
                  ('review' in a ? (a as import('@/modules/coaching').Past).review.methodDays : undefined) ??
                  {},
              ).length,
            )}{' '}
            روز
          </p>
          <details>
            <summary>تقویم ۲۸ روزه</summary>
            <div className={css.grid}>
              {Array.from({ length: 28 }, (_, i) => {
                const date = plusDays(x.start, i);
                return (
                  <span key={date}>
                    {faDate(date)} · {arm(x, date)}
                  </span>
                );
              })}
            </div>
          </details>
          {today && today <= until && (
            <p>
              بستن زودهنگام، سنجش را ناتمام می‌گذارد. برای مشاهده نتیجه از {faDate(plusDays(until, 1))} مرور
              کن.
            </p>
          )}
        </div>
      )}
      {result?.linked?.map((l) => (
        <div key={l.key}>
          <b>
            {work[l.key].title} · {faInt(l.n)} تلاش، {faInt(l.wins)}{' '}
            {l.key === 'contacts' ? 'خرید مرتبط' : 'قلم مکمل پذیرفته‌شده'}
          </b>
          <p>
            از پذیرش تا اکنون یا موعد · درآمد مرتبط {faInt(l.sales)} و سود فاکتورهای مرتبط {faInt(l.profit)}{' '}
            تومان، پیش از هزینه اقدام
          </p>
          <small>خرید همان روز ممکن است بدون این کار هم رخ دهد. این مبالغ را با نتیجه مقایسه جمع نکن.</small>
        </div>
      ))}
      {r && (
        <div className={css.tile}>
          <b>{r.kind === 'paired' ? 'سنجش با روزهای تصادفی' : 'تغییر مشاهده‌شده در کل فروشگاه'}</b>
          <p>{r.message}</p>
          <small>{r.more}</small>
          {r.range && (
            <p>
              بازه تفاوت سود مشاهده‌شده در جفت‌ها · {faInt(r.range[0])} تا {faInt(r.range[1])} تومان
            </p>
          )}
          {r.roi != null && (
            <p>
              بازده برآوردی هزینه اضافه طی آزمایش · {faInt(r.roi)}٪ با هزینه اضافه {faInt(r.deltaCost!)}{' '}
              تومان. فقط برای این دوره و هزینه‌های ثبت‌شده.
            </p>
          )}
          {r.warning && r.kind === 'history' && <p>محدودیت‌ها · {r.warning}</p>}
          {today && r.kind === 'paired' && r.status !== 'pending' && (
            <p>نتیجه اولیه است. اگر رویداد هم‌زمانی داشته‌ای در مرور ثبت کن تا در جمع‌بندی لحاظ شود.</p>
          )}
        </div>
      )}
    </div>
  );
}
