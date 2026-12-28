import Link from 'next/link';
import { redirect } from 'next/navigation';
import { getSessionClaims } from '@/lib/auth';
import { withTenant } from '@/lib/db';
import { faDate, faInt, faDateTime } from '@/lib/format';
import { journeyAction } from './actions';

const paths = {
  history: { title: 'سابقه فروش و مشتری دارم', first: 'فایل فاکتورها را وارد کن و جمع فروش را با دفترت تطبیق بده.', link: '/import', next: '/#calls-h', output: 'فهرست مشتریان قابل پیگیری با دلیل انتخاب، در صورت کفایت سابقه' },
  partial: { title: 'دفتر یا فایل ناقص دارم', first: 'یک نمونه از داده را وارد کن و ردیف‌های ردشده را بررسی کن.', link: '/import', next: '/import#health-h', output: 'گزارش کیفیت داده و مشخص شدن فیلدهای لازم برای تحلیل بعدی' },
  new: { title: 'ثبت منظم را تازه شروع می‌کنم', first: 'اولین فاکتور واقعی را ثبت کن. اگر مشتری شناخته شده است، او را روی فاکتور انتخاب کن.', link: '/sell', next:'/report', output:'خلاصه اولین فروش‌های ثبت‌شده' },
};

export default async function ServiceReview() {
  const claims = await getSessionClaims('/service-review');
  if (claims?.seller_role !== 'owner') redirect('/');
  const review = await withTenant(claims, async db => {
    const { rows: [schema] } = await db.query(`SELECT to_regclass('public.service_journeys') IS NOT NULL AND
      to_regprocedure('public.service_review_period()') IS NOT NULL AS ready`);
    if (!schema.ready) return null;
    const journey = (await db.query('SELECT path, started_at, delivered_at, acted_at FROM public.service_journeys WHERE seller_id=app.current_seller_id()')).rows[0];
    const summary = (await db.query(`SELECT b.*, t.*, i.*, c.*, m.* FROM public.service_review_period() b
    CROSS JOIN LATERAL (SELECT count(*) tasks, count(minutes) timed, sum(minutes) minutes FROM public.support_task_log WHERE done_at >= b.lo AND done_at < b.hi) t
    CROSS JOIN LATERAL (SELECT count(*) invoices,count(customer_id) identified, sum(subtotal - discount_amount) sales FROM public.v_valid_invoices WHERE status='completed' AND purchased_at >= b.lo AND purchased_at < b.hi) i
    CROSS JOIN LATERAL (SELECT count(*) contacts FROM public.call_logs WHERE called_at >= b.lo AND called_at < b.hi) c
    CROSS JOIN LATERAL (SELECT count(realized_delta) AS measured, sum(realized_delta) AS delta
      FROM public.expectation_vs_realized((b.hi AT TIME ZONE 'Asia/Tehran')::date + 1)
      WHERE starts_at >= b.lo AND starts_at < b.hi) m`)).rows[0];
    const meeting=(await db.query("select started,answers->>'product' product from public.store_interviews where seller_id=app.current_seller_id() order by started desc,id desc limit 1")).rows[0];
    return { journey, summary, meeting };
  });
  if (!review) return <main className="shell"><h1>شروع همکاری و گزارش دوره</h1>
    <p role="status">گزارش همکاری پس از به‌روزرسانی پایگاه داده فعال می‌شود.</p>
    <Link href="/report">مشاهده گزارش فروشگاه</Link></main>;
  const { journey, summary, meeting } = review;
  const path = paths[journey?.path as keyof typeof paths];
  return <main className="shell"><h1>شروع همکاری و گزارش دوره</h1>
    <section className="card"><div className="card-body"><h2>اولین خروجی فروشگاه</h2>
      {meeting&&<p>شروع با پشتیبان · {meeting.product} · {faDateTime(meeting.started)} <Link href="/value">توافق و نتیجه جلسه</Link></p>}
      <Link href="/#daily">اولویت امروز</Link>
      {!meeting&&!journey?.delivered_at && <form action={journeyAction}><input type="hidden" name="step" value="start"/>
        <label>کدام وضعیت به فروشگاهت نزدیک است؟ <select name="path" defaultValue={journey?.path ?? (Number(summary.invoices)?'history':'new')}>
          {Object.entries(paths).map(([key,p])=><option key={key} value={key}>{p.title}</option>)}</select></label> <button className="btn">ذخیره مسیر شروع</button></form>}
      {path && <>{!meeting&&!journey.delivered_at&&<p>{path.first} <Link href={path.link}>شروع کار</Link></p>}<p>اولین تحویل: {path.output}. <Link href={path.next}>مشاهده نتیجه</Link></p>
        <p>آغاز مسیر: {faDateTime(journey.started_at)}. دریافت نتیجه: {journey.delivered_at ? faDateTime(journey.delivered_at) : 'در انتظار تأیید مالک'}.</p>
        {journey.acted_at ? <p>اولین اقدام به تأیید مالک: {faDateTime(journey.acted_at)}، {faInt(Math.floor((+new Date(journey.acted_at)- +new Date(journey.started_at))/86400000))} روز پس از شروع مسیر.</p>
          : <form action={journeyAction}><input type="hidden" name="step" value={journey.delivered_at ? 'acted':'received'}/><button className="btn">{journey.delivered_at ? 'اولین اقدام را بر اساس این خروجی انجام دادم':'اولین خروجی را دریافت و بررسی کردم'}</button></form>}</>}
    </div></section>
    <section className="card"><div className="card-body"><h2>{summary.contract ? 'گزارش قرارداد سه‌ماهه تا تاریخ بررسی':'گزارش ۹۰ روز اخیر'}</h2>
      <p>{faDate(summary.lo)} تا {faDate(summary.hi)}</p>
      <p>پشتیبانی: {faInt(Number(summary.tasks))} کار انجام شد. زمان {faInt(Number(summary.timed))} کار ثبت شده است{summary.minutes != null ? '، جمعاً ' + faInt(Number(summary.minutes)) + ' دقیقه' : ''}.</p>
      <p>{faInt(Number(summary.contacts))} پیگیری ثبت شده است. از {faInt(Number(summary.invoices))} فاکتور تکمیل‌شده، {faInt(Number(summary.identified))} فاکتور مشتری مشخص دارد.</p>
      <p>درآمد فروش کالا پس از تخفیف، بدون مالیات و ارسال: {summary.sales == null ? 'فاکتوری در این بازه ثبت نشده' : faInt(Number(summary.sales)) + ' تومان'}. برای سنجش سهم بازاریابی، نتیجه کمپین و گروه مقایسه را ببین.</p>
      <p>کمپین‌های مشوق‌دار شروع‌شده در دوره با نتیجه ثبت‌شده: {faInt(Number(summary.measured))}. سود اضافه برآوردشده نسبت به گروه مقایسه: {summary.delta == null ? 'هنوز نتیجه قابل محاسبه نداریم' : faInt(Number(summary.delta)) + ' تومان'}.</p>
      <p>پیشنهاد دوره بعد: {Number(summary.invoices) === 0 ? 'ابتدا ثبت فاکتور را منظم کنید.' : Number(summary.identified) < Number(summary.invoices)/2 ? 'در خریدهای بعدی، مشتری شناخته‌شده را به فاکتور وصل کنید تا پیگیری‌ها قابل سنجش شوند.' : Number(summary.contacts) === 0 ? 'با فهرست تماس امروز یک پیگیری ثبت کنید.' : 'نتیجه پیگیری‌های انجام‌شده را مرور و اقدام بعدی را انتخاب کنید.'}</p>
      <Link href="/uplift">اثر اندازه‌گیری‌شده کمپین‌ها</Link> · <Link href="/billing">بررسی تمدید</Link>
    </div></section></main>;
}
