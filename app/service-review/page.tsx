import {RealGrowth} from '../real-growth';
import Link from 'next/link';
import { redirect } from 'next/navigation';
import { getSessionClaims } from '@/lib/auth';
import { withTenant } from '@/lib/db';
import { TermReport } from '../billing/report';
import { termReview } from '@/lib/term-review.mjs';
import { evidence } from './evidence';
import { faInt, faDateTime } from '@/lib/format';
import { journeyAction } from './actions';

const paths = {
  history: { title: 'سابقه فروش و مشتری دارم', first: 'فایل فاکتورها را وارد کن و جمع فروش را با دفترت تطبیق بده.', link: '/import', next: '/?follow=1&journey=1#calls-h', output: 'فهرست مشتریان قابل پیگیری با دلیل انتخاب، در صورت کفایت سابقه' },
  partial: { title: 'دفتر یا فایل ناقص دارم', first: 'یک نمونه از داده را وارد کن و ردیف‌های ردشده را بررسی کن.', link: '/import', next: '/import?journey=1#health-h', output: 'گزارش کیفیت داده و مشخص شدن فیلدهای لازم برای تحلیل بعدی' },
  new: { title: 'ثبت منظم را تازه شروع می‌کنم', first: 'اولین فاکتور واقعی را ثبت کن. اگر مشتری شناخته شده است، او را روی فاکتور انتخاب کن.', link: '/sell', next:'/report?journey=1', output:'خلاصه اولین فروش‌های ثبت‌شده' },
};

export default async function ServiceReview() {
  const claims = await getSessionClaims('/service-review');
  if (claims?.seller_role !== 'owner') redirect('/');
  const review = await withTenant(claims, async db => {
    const { rows: [schema] } = await db.query(`SELECT to_regclass('public.service_journeys') IS NOT NULL AND
      to_regprocedure('app.inquiry_matches(timestamptz,timestamptz)') IS NOT NULL AND
      exists(select from information_schema.columns where table_schema='public' and table_name='service_journeys' and column_name='useful_at') AS ready`);
    if (!schema.ready) return null;
    const journey = (await db.query('SELECT path, started_at, opened_at, useful_at, external_at, delivered_at, acted_at FROM public.service_journeys WHERE seller_id=app.current_seller_id()')).rows[0];
    return {journey,available:await evidence(db),rows:await termReview(db)};
  });
  if (!review) return <main className="shell"><h1>شروع همکاری و گزارش دوره</h1>
    <p role="status">گزارش همکاری پس از به‌روزرسانی پایگاه داده فعال می‌شود.</p>
    <Link href="/report">مشاهده گزارش فروشگاه</Link></main>;
  const { journey, available, rows } = review;
  const path = paths[journey?.path as keyof typeof paths];
  const ready=available[journey?.path as keyof typeof paths];
  return <main className="shell"><h1>شروع همکاری و گزارش دوره</h1>

      <RealGrowth claims={claims} mode="coach" />
    <section className="card"><div className="card-body"><h2>اولین خروجی فروشگاه</h2>
      {!journey?.delivered_at && <form action={journeyAction}><input type="hidden" name="step" value="start"/>
        <label>کدام وضعیت به فروشگاهت نزدیک است؟ <select name="path" required defaultValue={journey?.path ?? ''}><option value="" disabled>مسیر را انتخاب کن</option>
          {Object.entries(paths).map(([key,p])=><option key={key} value={key}>{p.title}</option>)}</select></label> <button className="btn">ذخیره مسیر شروع</button></form>}
      {path && <><p>{path.title} · آغاز {faDateTime(journey.started_at)}</p>
        {ready ? <p>خروجی در دسترس است · <Link href={path.next}>{path.output}</Link></p> :
          <p>فعلاً خروجی قابل مشاهده نیست. {journey.path==='history'&&available.new?'اجازه پیام و اطلاعات تماس مشتریان را بررسی کن.':path.first} <Link href={path.link}>شروع کار</Link></p>}
        {journey.path==='new'&&available.saleAt&&<p>اولین فروش معتبر · {faDateTime(available.saleAt)}</p>}
        {journey.path==='partial'&&available.importAt&&<p>اولین ورود موفق داده · {faDateTime(available.importAt)}</p>}
        {journey.opened_at&&<p>اولین باز شدن گزارش از این مسیر · {faDateTime(journey.opened_at)}</p>}
        {journey.external_at?<p>اعلام دریافت تحلیل خارج از اپ · {faDateTime(journey.external_at)}</p>:<details><summary>تحلیل خارج از اپ</summary><form action={journeyAction}><input type="hidden" name="step" value="external"/><button className="btn">نتیجه جلسه را بیرون از اپ دریافت کردم</button></form></details>}
        {journey.delivered_at && <p>اعلام دریافت توسط مالک · {faDateTime(journey.delivered_at)}</p>}
        {journey.useful_at?<p>اولین تأیید مفید بودن گزارش · {faDateTime(journey.useful_at)}</p>:journey.opened_at&&journey.delivered_at&&<form action={journeyAction}><input type="hidden" name="path" value={journey.path}/><input type="hidden" name="step" value="useful"/><button className="btn">این گزارش به تصمیم من کمک کرد</button></form>}
        {journey.acted_at ? <p>اولین اقدام به گفته مالک · {faDateTime(journey.acted_at)}، {faInt(Math.floor((+new Date(journey.acted_at)- +new Date(journey.started_at))/86400000))} روز پس از شروع مسیر.</p>
          : ready && journey.opened_at && <form action={journeyAction}><input type="hidden" name="path" value={journey.path}/><input type="hidden" name="step" value={journey.delivered_at ? 'acted':'received'}/><button className="btn">{journey.delivered_at ? 'اولین اقدام را بر اساس این خروجی انجام دادم':'اولین خروجی را دریافت و بررسی کردم'}</button></form>}
        <small>اعلام مالک جدا از شواهد فعلی فروشگاه است و اثر اقدام را اثبات نمی‌کند.</small></>}
    </div></section>
    <TermReport rows={rows} available={available}/>
    <Link href="/billing">بررسی تمدید</Link></main>;
}
