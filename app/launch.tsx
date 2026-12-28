import Link from 'next/link';
import { revalidatePath } from 'next/cache';
import { businessToday, analyticsAsOf } from '@/lib/as-of';
import { faDate, faInt as n, faToman as money } from '@/lib/format';
import { getSessionClaims } from '@/lib/auth';
import { withTenant } from '@/lib/db';
import { guarded } from '@/lib/flash';
import { claimsFor } from '@/modules/support';
import { kinds, barriers, saveLaunch, type Launch } from '@/modules/acquisition/launch';

async function begin(store: string, day: string, support: boolean, form: FormData) {
  'use server';
  return guarded(async () => {
    const c = await getSessionClaims(support ? '/support' : '/');
    if (
      !c ||
      day !== businessToday() ||
      day !== analyticsAsOf() ||
      (support ? c.seller_role !== 'support' : c.seller_role !== 'owner' || c.seller_id !== store)
    )
      throw Error('فروشگاه یا روز تغییر کرد. صفحه را تازه کن.');
    await withTenant(support ? claimsFor(c, store) : c, (db) => saveLaunch(db, day, form));
    revalidatePath('/', 'layout');
  });
}
export function LaunchCard({
  g,
  day,
  store,
  support = false,
  edit = true,
}: {
  g?: Launch | null;
  day: string;
  store: string;
  support?: boolean;
  edit?: boolean;
}) {
  if (day !== businessToday() || day !== analyticsAsOf() || (!g && !edit)) return null;
  const field = (key: string, label: string) => (
    <label>
      {label}
      <input type="text" name={key} inputMode="numeric" dir="ltr" maxLength={20} placeholder="اختیاری" />
    </label>
  );
  return (
    <section className="card card-body" aria-label="هدف شروع">
      {g && (
        <>
          <strong>
            {g.expired ? 'نتیجه دوره قبل' : 'هدف آزمایشی '+n(g.duration)+' روزه'} · {money(g.target)}
          </strong>
          <small>
            از {faDate(g.started)} تا {faDate(g.ends)} · {kinds[g.kind]} · {barriers[g.barrier]}
          </small>
          <p>
            فروش ثبت‌شده پس از تخفیف {money(g.actual)} ·{' '}
            {g.gap ? 'مانده ' + money(g.gap) : 'هدف فروش پوشش داده شد'}
          </p>
          {!g.slow && !g.expired && g.gap > 0 && (
            <small>
              میانگین لازم از امروز تا پایان دوره، روزی {money(g.daily)} در {g.businessLeft?'حدود '+n(g.businessLeft)+' روز کاری':' '+n(g.left)+' روز تقویمی'}
            </small>
          )}
          {g.review && (
            <p>
              {g.review}{' '}
              {g.behind && !g.expired
                ? '· از روند یکنواخت عقب هستیم. فروش‌های ثبت‌نشده و زمان تصمیم مشتری را بررسی کن.'
                : ''}
            </p>
          )}
          {g.breakeven != null && g.target < g.breakeven && (
            <p className="notice">
              {g.capacity != null && g.capacity < g.breakeven ? 'ظرفیت اعلامی' : 'هدف فعلی'} هزینه‌ها را پوشش
              نمی‌دهد. نقطه سربه‌سر تقریبی {money(g.breakeven)} است.
            </p>
          )}
          <details>
            <summary>مبنای هدف و نتیجه فروش</summary>
            <p>
              {n(g.orders)} فاکتور در {n(g.days)} روز فروش ·{' '}
              {g.profit == null
                ? 'برای محاسبه سود، فروش و بهای معتبر لازم است.'
                : 'سود ثبت‌شده فاکتورها ' + money(g.profit)}
            </p>
            {g.baseline != null && (
              <p>
                فروش معمول {money(g.baseline)}{' '}
                {g.extra != null && g.extra > 0
                  ? ' · حدود ' + n(g.extra) + ' خرید بیشتر در کل دوره با میانگین مشابه'
                  : ''}
              </p>
            )}
            {g.capacity != null && <p>ظرفیت برآوردی {money(g.capacity)}</p>}
            {g.desired != null && <p>مبلغ دلخواه {money(g.desired)}</p>}
            {g.breakeven != null && <p>فروش سربه‌سر تقریبی {money(g.breakeven)}</p>}
            <small>
              این فروش‌ها اثر قطعی اقدام را نشان نمی‌دهند. مبلغ اولیه ثابت می‌ماند. هدف رسمی مالک اولویت دارد.
            </small>
          </details>
          {!support && <Link href="/goal">بررسی هدف رسمی</Link>}
        </>
      )}
      {edit && (!g || g.expired) && (
        <details>
          <summary>{g ? 'شروع دوره بعد' : 'هدف فروش دوره را مشخص کن'}</summary>
          <form action={begin.bind(null, store, day, support)} className="stack-form">
            <small>
              همه مبالغ به تومان است. برای شروع یک برآورد کافی است. اگر عددی نداری، با کار امروز شروع کن.
            </small>
            <label>
              وضعیت فروشگاه
              <select name="kind" defaultValue="existing">
                {Object.entries(kinds).map(([v, t]) => (
                  <option key={v} value={v}>
                    {t}
                  </option>
                ))}
              </select>
            </label>
            <label>
              مانع اصلی
              <select name="barrier">
                {Object.entries(barriers).map(([v, t]) => (
                  <option key={v} value={v}>
                    {t}
                  </option>
                ))}
              </select>
            </label>
            {field('duration','طول دوره به روز، از ۳۰ تا ۳۶۵، پیش‌فرض ۳۰')}
            {field('desired', 'هدف عملیاتی دوره')}
            {field('baseline', 'فروش معمول دوره برای فروشگاه باسابقه')}
            <details>
              <summary>برآورد ظرفیت یا فروش سربه‌سر</summary>
              <small>
                در حالت سابقه محدود، اگر مبلغ خرید را خالی بگذاری و حداقل سه فاکتور معتبر در ۳۰ روز گذشته
                داشته باشی، میانگین آن‌ها را استفاده می‌کنیم.
              </small>
              {field('days', 'روزهای کاری دوره')}
              {field('buyers', 'حداکثر خرید قابل انجام در روز')}
              {field('ticket', 'میانگین مبلغ یک خرید')}
              {field('cost', 'هزینه ثابت دوره')}
              {field('margin', 'از هر ۱۰۰ تومان فروش پس از هزینه‌های متغیر چند تومان می‌ماند؟')}
            </details>
            <small>
              هدف انتخابی تا سقف ظرفیت ثبت می‌شود. بدون آن، فروش معمول مبناست. ظرفیت و فروش
              سربه‌سر هدف خودکار نیستند. این برآورد در طول دوره ثابت است و تعهد مالک نیست.
            </small>
            <button className="btn btn-primary">شروع با هدف آزمایشی</button>
          </form>
        </details>
      )}
    </section>
  );
}
