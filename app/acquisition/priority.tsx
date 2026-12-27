import Link from 'next/link';
import { faInt as n, faToman as money } from '@/lib/format';
import type { evidence } from '@/modules/acquisition/balance';
export default function Priority({
  info: b,
  active = false,
}: {
  info: Awaited<ReturnType<typeof evidence>> & { hold?: string };
  active?: boolean;
}) {
  const top = b.counter[0],
    r = b.rates;
  const [action, href] = r.waiting
    ? ['اول به ' + n(r.waiting) + ' متقاضی سررسیدشده پاسخ بده', '/acquisition/hub#leads']
    : active
      ? ['نتیجه برنامه جاری و مانده بودجه را ببین', '/acquisition/plan#record']
      : b.covered && b.individual
        ? ['هدف پوشش دارد. هزینه‌ها و خریدها را بررسی کن', '/value']
        : b.covered
          ? ['فعلاً تبلیغ تازه لازم به نظر نمی‌رسد. مشتریان فعلی را بررسی کن', '/customers']
          : b.hold
            ? [b.hold, '/acquisition/outreach']
            : top && top.total >= 3 && top.reason === 'out_of_stock'
              ? ['پیش از تبلیغ، جایگزین موجود برای ' + top.product + ' پیدا کن', '/content/studio']
              : b.individual
                ? ['ابتدا مبلغ و موعد تصمیم متقاضیان را بررسی کن', '/acquisition/hub#leads']
                : b.revenue == null || b.rest == null || b.net == null || (!b.rest && !b.net)
                  ? ['ابتدا خریدهای تکراری و مشتریان آماده بازگشت را بررسی کن', '/customers']
                  : ['برای فاصله باقی‌مانده یک محل معرفی انتخاب کن', '/acquisition/outreach'];
  return (
    <section className="card card-body">
      <h2>اولویت امروز فروشگاه</h2>
      <Link className="btn btn-primary" style={{ whiteSpace: 'normal', height: 'auto' }} href={href}>
        {action}
      </Link>
      {b.individual ? (
        <p>در این الگو خرید تکراری را از مانده هدف کم نمی‌کنیم. تا ثبت فاکتور، مبلغ مذاکره فروش نیست.</p>
      ) : (
        <>
          <p>
            برآورد از مشتریان قبلی در {n(b.days)} روز آینده · فروش {money(b.revenue)} · سود {money(b.gain)}
          </p>
          {b.revenue == null ? (
            <p>سابقه تکرار خرید کافی نیست. سهم جذب را صفر یا کل مانده فرض نکنید.</p>
          ) : (
            <p>
              فاصله پس از این برآورد برای اهداف تعیین‌شده · فروش {money(b.rest)} · سود {money(b.net)}
            </p>
          )}
        </>
      )}
      {top && (
        <p>
          از پیشخوان · {top.product} · {n(top.total)} بار {reason(top.reason)}
        </p>
      )}
      <details>
        <summary>مبنای محاسبه و تقاضای بدون خرید</summary>
        <p>
          میانه سه دوره متوالی قبل از امروز، هر دوره {n(b.days)} روز، فقط خرید افرادی که پیش از آن دوره هم
          خریدار بوده‌اند. حداقل سه نفر در هر دوره لازم است. این برآورد به تغییر فصل و قیمت حساس است. مبلغ سود
          با بهای ناقص نمایش داده نمی‌شود.
        </p>
        {b.periods.map((p, i) => (
          <p key={i}>
            دوره {n(i + 1)} از آخر · {n(p.people)} نفر · فروش {money(p.sales)} · سود {money(p.profit)}
          </p>
        ))}
        <Link href="/customers">تحلیل مشتریان و گروه‌های خرید</Link>
        <p>
          درخواست‌های حضوری بدون مشخصات مشتری در ۳۰ روز، شامل امروز. هر ردیف تعداد درخواست است، افراد ممکن است
          تکراری باشند.
        </p>
        {b.counter.map((x) => (
          <p key={x.product + x.reason}>
            {x.product} · {n(x.total)} بار {reason(x.reason)}
          </p>
        ))}
        <Link href="/inquiries#lost-h">گزارش تقاضای ازدست‌رفته</Link> ·{' '}
        <Link href="/sell">ثبت در پیشخوان</Link>
      </details>
    </section>
  );
}
function reason(s: string) {
  return s === 'too_expensive'
    ? 'قیمت بالا'
    : s === 'out_of_stock'
      ? 'ناموجود'
      : s === 'thinking'
        ? 'تردید'
        : 'سایر';
}
