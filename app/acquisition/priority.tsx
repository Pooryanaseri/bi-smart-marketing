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
  const top = b.counter[0];
  return (
    <details className="home-more">
      <summary>سهم مشتریان قبلی و ظرفیت جذب {active ? '· برنامه فعال' : ''}</summary>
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
    </details>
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
