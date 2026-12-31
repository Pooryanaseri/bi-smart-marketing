import { nextStep, type evidence } from '../service-review/evidence';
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
export function TermReport({ rows,available }: { available:Awaited<ReturnType<typeof evidence>>; rows: Awaited<ReturnType<typeof termReview>> }) {
  const step=nextStep(available);
  return (
    <section id="term" className="card card-body">
      <h2>گزارش عملکرد دوره اشتراک</h2>
      <p>گام بعدی · <Link href={step.url}>{step.label}</Link></p>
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
            دفتر کار مربی، جدا از جلسات و برنامه‌ها · {faInt(+r.tasks)} کار، {+r.timed ? faInt(+r.minutes)+' دقیقه برای '+faInt(+r.timed)+' کار':'زمان ثبت نشده'}
          </p>
          <p>
            وضعیت پایان بازه با احتساب کارهای باز منتقل‌شده · {faInt(+r.programs)} برنامه، {faInt(+r.finished)} نتیجه و{' '}
            {faInt(+r.waiting)} کار باز
          </p>
          <p>{faInt(+r.contacts)} پیگیری · {faInt(+r.identified)} فاکتور با مشتری مشخص</p>
          <p>پوشش تطبیق پس از ۱۴ روز · {faInt(+r.trackable)} از {faInt(+r.mature)} {+r.mature>0&&'('+faInt(Math.round(+r.trackable*100/+r.mature))+'٪)'} · بدون شناسه مشتری {faInt(+r.mature- +r.trackable)}</p>
          <p>خرید مستند طی ۱۴ روز · {+r.trackable ? faInt(+r.converted)+' از '+faInt(+r.trackable)+' ('+faInt(Math.round(+r.converted*100/+r.trackable))+'٪)، از این تعداد خرید همان کالا '+faInt(+r.same_item) : 'نرخ قابل محاسبه نیست'}</p>
          <small>هر فاکتور یک بار به حساب می‌آید. خرید بعدی می‌تواند مربوط به کالاهای دیگر باشد.</small>
          <p><Link href="/uplift">کمپین‌های دارای گروه مقایسه با نتیجه قابل سنجش</Link> · {faInt(+r.measured)}، سود اضافه برآوردی {r.delta==null?'نامشخص':faToman(r.delta)}</p>
          <details><summary>روند فروش ماهانه از شروع اشتراک</summary>
          {r.trend?.map((t:{month:string;sales:number})=><p key={t.month}>از {faDate(t.month)} · {faToman(t.sales)}</p>)}<small>بازه آخر می‌تواند ناقص باشد. مرزهای این گزارش به اشتراک وابسته‌اند و ممکن است با بازه هدف درآمد متفاوت باشند.</small></details>
          <p>هزینه واقعی ثبت‌شده اقدامات · {r.costs === null ? 'گزارش نشده' : faToman(r.costs)}</p>
          <small>
            هزینه اقدام جدا نمایش داده می‌شود. کل فروش دوره را نمی‌توان به مربی یا یک اقدام نسبت داد.
          </small>
          {r.items?.map((b, j) => (
            <details key={j}>
              <summary>
                {b.source&&b.source+" · "}{b.issue||"برنامه انتقالی"} · {status[b.state]}
              </summary>
              <p>
                {b.action} · مسئول {b.person||'ثبت نشده'} · موعد {b.end&&/^\d{4}-\d{2}-\d{2}$/.test(b.end)?faDate(b.end):b.end||'تعیین نشده'}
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
