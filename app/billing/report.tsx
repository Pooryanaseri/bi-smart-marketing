import Link from 'next/link';
import { faDate, faInt, faToman } from '@/lib/format';
import { termReview } from '@/lib/term-review.mjs';
const status: Record<string, string> = {
  pending: 'منتظر بررسی',
  ready: 'آماده اجرا',
  consent: 'منتظر مالک',
  info: 'نیاز به اطلاعات',
  done: 'ثبت نتیجه',
  rejected: 'رد شده',
  cancelled: 'لغو شده',
};
export function TermReport({ rows }: { rows: Awaited<ReturnType<typeof termReview>> }) {
  return (
    <section id="term" className="card card-body">
      <h2>گزارش عملکرد دوره اشتراک</h2>
      {!rows.length && <p>هنوز دوره‌ای با تاریخ شروع و پایان قابل بررسی ندارید.</p>}
      {rows.map((r, i) => (
        <details key={String(r.a)} open={i === 0}>
          <summary>
            {faDate(r.a)} تا {faDate(r.b)} · {r.ended ? 'گزارش پایانی' : 'تا امروز'}
          </summary>
          <p>
            فروش {faToman(r.revenue)} در {faInt(+r.orders)} فاکتور تکمیل‌شده · سود ثبت‌شده فاکتورها{' '}
            {r.profit === null ? 'نامشخص' : faToman(r.profit)}
          </p>
          <p>
            درخواست خرید {faInt(+r.requests)} · جلسات ثبت‌شده {faInt(+r.meetings)}
          </p>
          <p>
            فعالیت ثبت‌شده مربی · {faInt(+r.tasks)} کار و {faInt(+r.minutes)} دقیقه
          </p>
          <p>
            برنامه‌ها بر اساس آخرین تغییر · {faInt(+r.programs)} برنامه، {faInt(+r.finished)} نتیجه و{' '}
            {faInt(+r.waiting)} کار باز
          </p>
          <p>هزینه واقعی ثبت‌شده اقدامات · {r.costs === null ? 'گزارش نشده' : faToman(r.costs)}</p>
          <small>
            هزینه اقدام جدا نمایش داده می‌شود. کل فروش دوره را نمی‌توان به مربی یا یک اقدام نسبت داد.
          </small>
          {r.items?.map((b, j) => (
            <details key={j}>
              <summary>
                {b.issue} · {status[b.state]}
              </summary>
              <p>
                {b.action} · مسئول {b.person}
              </p>
              <p>{b.result || 'نتیجه ثبت نشده است.'}</p>
            </details>
          ))}
        </details>
      ))}
      <Link href="/decisions">مرور برنامه‌ها و نتایج</Link> ·{' '}
      <Link href="/care">ارزیابی مربی و تماس با سرپرست</Link>
    </section>
  );
}
