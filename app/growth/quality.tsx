import type { Journal, Plan } from '@/modules/coaching';
import { quality } from '@/lib/growth-quality';
import { faInt } from '@/lib/format';
import css from './growth.module.css';

export function Forecast({ a }: { a: Plan }) {
  const f = a.forecastRecord;
  if (!f) return null;
  const amount = (n: number | null) => (n == null ? 'نامطمئن' : faInt(n) + ' تومان');
  return (
    <aside className={css.tile}>
      <b>پیش‌بینی ثبت‌شده هنگام پذیرش · {f.week ? 'هفت روز' : 'یک روز'}</b>
      {f.trial ? (
        <p>آزمون بدون وعده مالی است و در نرخ موفقیت نمی‌آید.</p>
      ) : (
        <>
          <p>
            مبنای درآمد {amount(f.baseSales)} · انتظار افزایش {amount(f.sales)} · کسری آغاز برنامه{' '}
            {amount(f.gap)}
          </p>
          <p>
            مبنای سود {amount(f.baseProfit)} · انتظار سود اضافه پس از هزینه و زمان {amount(f.net)} · کسری آغاز
            برنامه {amount(f.profitGap)}
          </p>
          <small>
            سقف اجرا {faInt(f.minutes)} دقیقه و {amount(f.cash)}. روش برآورد مبنا ·{' '}
            {f.salesModel ?? 'نامعلوم'} و {f.profitModel ?? 'نامعلوم'}.
          </small>
        </>
      )}
    </aside>
  );
}
export function Scorecard({ j, today }: { j: Journal; today: string }) {
  const q = quality(j, today);
  return (
    <section id="coach-quality" className={'card card-body ' + css.group}>
      <h2>کارنامه پیشنهادهای کیمیاگر</h2>
      {!j.outcomeHistory ? (
        <p>
          برای خواندن سابقه کامل، به‌روزرسانی پایگاه داده کارنامه لازم است. ارزیابی فعلی به ۴۰ مرور آخر محدود
          است.
        </p>
      ) : null}
      <p>{q.summary}</p>
      <small>
        مقدار مثبت در تغییر فاصله یعنی کسری کمتر شده است. خطای مثبت یعنی برآورد بیش از عملکرد بوده است. این
        مقایسه تغییر هم‌زمان فروشگاه را نشان می‌دهد و اثر قطعی اقدام را ثابت نمی‌کند.
      </small>
      <details>
        <summary>جزئیات روش‌ها، دوره قبل و موارد کنارگذاشته‌شده</summary>
        <p>
          هر تعهد پذیرفته‌شده یک بار سنجیده می‌شود. برای موفقیت، افزایش درآمد و سود اقتصادی باید هر دو به
          برآورد برسند، کسری حداقل یک هدف کمتر شود و زمان و هزینه از برنامه بیشتر نشوند. رسیدن به برآورد لزوماً
          به معنی رسیدن به کل هدف نیست.
        </p>
        {q.byLabel.map((g) => (
          <div key={g.label} className={css.tile}>
            <b>{g.label}</b>
            <p>{g.message}</p>
          </div>
        ))}
        <p>۹۰ روز پیش از آن · {q.before.message}</p>
        <p>خارج از امتیاز در ۱۸۰ روز · {q.excluded.join('، ') || 'موردی ثبت نشده است.'}</p>
        <small>
          مبنای مقایسه، پیش‌بینی ثبت‌شده برای همان روز یا هفته است. گروه‌های کم‌نمونه، تغییر روش‌ها و عوامل
          بیرونی را بررسی کن. پس از سه بیش‌برآورد ناموفق پیاپی، پیشنهاد تکرار محدود یا متوقف می‌شود. تجربه
          ترکیبی جدا از روش‌های تکی ارزیابی می‌شود.
        </small>
      </details>
    </section>
  );
}
