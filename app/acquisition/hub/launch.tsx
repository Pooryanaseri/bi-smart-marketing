import Link from 'next/link';
import { planAction } from '../plan/actions';
import type { Plan } from '@/modules/acquisition/plan';
import type { coach, Facts } from '@/lib/acquisition-plan';
const n = (x: number) => x.toLocaleString('fa-IR');
export function Launch({
  day,
  p,
  f,
  report,
}: {
  day: string;
  p: Plan | null;
  f: Facts | null;
  report: ReturnType<typeof coach> | null;
}) {
  if (p && !p.spec.launch) return null;
  const a = p?.spec.launch;
  return (
    <section id="launch">
      <h2>از صفر تا اولین مشتری‌ها</h2>
      {a && p && f && report ? (
        <>
          <strong>
            {a.city} · {p.spec.audience} · {n(f.buyers)} از {n(a.count)} خریدار هدف افتتاحیه
          </strong>
          <progress max={a.count} value={Math.min(f.buyers, a.count)} aria-label="خریداران افتتاحیه" />
          <p>
            تا پایان امروز با فرض برنامه، {n(report.views)} نفر تازه باید پیشنهاد را ببینند و{' '}
            {n(report.today)} استعلام تازه لازم است. سقف هزینه امروز {n(report.daily)} تومان است.
          </p>
          <p>{report.action}</p>
          {p.days > 0 && !report.achieved && (
            <p>
              <b>
                کار روز {n(p.spec.duration - p.days + 1)} در {a.city} ·{' '}
              </b>
              {f.waiting
                ? 'اول درخواست‌های امروز را پاسخ بده و نتیجه را ثبت کن.'
                : f.stock >= 3 && f.stock >= f.price
                  ? 'پیشنهاد افتتاحیه را به کالای موجود تغییر بده.'
                  : f.price >= 3
                    ? 'برای هر بودجه یک گزینه با قیمت نهایی آماده کن.'
                    : p.days === p.spec.duration
                      ? 'از پنج نفر در محل درباره نیاز خریدشان بپرس و دو پیشنهاد را آماده کن.'
                      : (p.reach ?? 0) > 0 && f.people * 100 < (p.reach ?? 0) * p.spec.contact
                        ? 'عنوان محلی دوم را امتحان کن. محل انتشار و مخاطب را ثابت نگه دار.'
                        : f.buyers >= 50
                          ? 'سهم خرید دوم و سود مسیرهای قبلی را مرور کن و فقط مسیر سودده را گسترش بده.'
                          : f.buyers >= 10
                            ? 'از خریداران راضی دعوت کن پیوند معرفی خود را به یک دوست برسانند.'
                            : (p.spec.duration - p.days) % 2
                              ? 'با یک ' + a.complement + ' درباره معرفی آزمایشی توافق کن.'
                              : 'صفحه افتتاحیه را در محل رفت‌وآمد مخاطب نشان بده و تعداد مخاطبان تازه را بشمار.'}
            </p>
          )}
          <details>
            <summary>راهنمای اجرای افتتاحیه</summary>
            <ol>
              <li>
                برای {p.spec.audience} در {a.city} دو انتخاب موجود در دو بازه قیمت مشخص کن. قیمت و شرایط خرید
                را کنار هم بگذار.
              </li>
              <li>
                <a href="#landing">صفحه محلی افتتاحیه</a> را با پیشنهاد «{p.spec.offer}» بساز و کد آن را در
                محل رفت‌وآمد مشتری قرار بده.
              </li>
              <li>
                با یک {a.complement} در {a.city} برای معرفی دوطرفه مذاکره کن. برای هر مسیر صفحه جدا بساز.{' '}
                <a href="#partners">بررسی همکارها</a>
              </li>
              <li>
                {f.waiting
                  ? 'اول به درخواست‌های سررسیدشده جواب بده.'
                  : !f.people
                    ? 'از پنج نفر در محل بپرس کدام گزینه برایشان جذاب‌تر است و دلیل را در استعلام ثبت کن.'
                    : f.mature >= 10 && f.matureBuyers * 100 < f.mature * p.spec.convert
                      ? 'نسخه دوم پیشنهاد را در یک صفحه آزمایشی بسنج. هزینه را افزایش نده.'
                      : 'بعد از خرید، دلیل انتخاب و منبع آشنایی را ثبت کن.'}
              </li>
            </ol>
          </details>
          <p>
            هر شب دسترسی و هزینه تجمعی را ثبت کن تا برنامه فردا بر اساس فروش، بودجه و درخواست‌های باز اصلاح
            شود.
          </p>
          <Link href="/acquisition/plan">ثبت عملکرد و بررسی فاصله تا هدف مالی</Link>
        </>
      ) : (
        <details>
          <summary>برنامه افتتاحیه محلی بساز</summary>
          <p>
            بدون فهرست مشتری قبلی شروع کن. اعداد اولیه فرض هستند. با ثبت عملکرد، کار روزانه دوباره محاسبه
            می‌شود.
          </p>
          <form action={planAction}>
            <input type="hidden" name="op" value="launch" />
            <input type="hidden" name="day" value={day} />
            <input type="hidden" name="channel" value="offline" />
            <label>
              تعداد خریدار جدید
              <select name="count">
                {[10, 50, 100].map((x) => (
                  <option key={x} value={x}>
                    {n(x)}
                  </option>
                ))}
              </select>
            </label>
            {Object.entries({
              city: 'شهر یا محله',
              audience: 'مخاطب مشخص',
              complement: 'صنف مکمل',
              offer: 'پیشنهاد اول',
              alternative: 'پیشنهاد دوم',
            }).map(([k, t]) => (
              <label key={k}>
                {t}
                <input
                  name={k}
                  required
                  minLength={k === 'city' || k === 'complement' ? 2 : 3}
                  maxLength={60}
                  defaultValue={
                    k === 'offer'
                      ? 'بودجه‌ت رو بگو تا دو گزینه مناسب نشونت بدیم.'
                      : k === 'alternative'
                        ? 'برای چه کسی خرید می‌کنی؟ با هم انتخاب کنیم.'
                        : ''
                  }
                />
              </label>
            ))}
            {Object.entries({
              ticket: 'میانگین خرید',
              unit: 'سود هر خرید پیش از جذب',
              risk: 'ذخیره ریسک هر خرید',
              budget: 'کل بودجه',
              duration: 'مدت به روز، حداکثر ۹۰',
              contact: 'درصد استعلام از مخاطب',
              convert: 'درصد خرید از استعلام',
            }).map(([k, t]) => (
              <label key={k}>
                {t}
                {['duration', 'contact', 'convert'].includes(k) ? '' : ' (تومان)'}
                <input
                  name={k}
                  inputMode="numeric"
                  required
                  defaultValue={
                    ({ budget: 0, duration: 30 } as Record<string, number>)[
                      k
                    ]
                  }
                />
              </label>
            ))}
            <p>
              اگر هنوز نرخ‌ها را نمی‌دانید، <Link href="/acquisition/outreach">یک مسیر رایگان</Link> را امتحان کنید. سود هر خرید باید از ذخیره ریسک بیشتر باشد. اگر بودجه بالا باشد، هدف مالی ممکن است خریدار بیشتری
              لازم داشته باشد.
            </p>
            <button>شروع برنامه محلی</button>
          </form>
        </details>
      )}
    </section>
  );
}
