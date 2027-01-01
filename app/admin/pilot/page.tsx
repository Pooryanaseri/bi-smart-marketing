import Link from 'next/link';
import { notFound, redirect } from 'next/navigation';
import { getSessionClaims } from '@/lib/auth';
import { withTenant } from '@/lib/db';
import { businessToday } from '@/lib/as-of';
import { faDate, faInt as n, faToman } from '@/lib/format';
import { amOperator, operatorStores } from '@/modules/billing';
import { portfolio, amount, type Ledger } from '@/lib/commercial';
import { toLatinDigits } from '@/lib/digits.mjs';
const types = { new: 'اشتراک اول', ongoing: 'در دوره', renewed: 'تمدید', lost: 'عدم تمدید' };
const fields = {
  earned: 'سهم درآمد اشتراک این ماه',
  marketing: 'هزینه جذب فروشگاه',
  other_cost: 'سایر هزینه‌ها',
  minutes: 'کل دقیقه کار واقعی مربی شامل جلسه، آماده‌سازی و پیگیری',
  hourly: 'هزینه هر ساعت',
};
function period(v: string) {
  return /^20\d\d-(0[1-9]|1[0-2])$/.test(v) && v <= businessToday().slice(0, 7) ? v : null;
}
async function save(f: FormData) {
  'use server';
  const c = await getSessionClaims('/admin/pilot');
  if (!c) redirect('/');
  const get = (k: string) => String(f.get(k) ?? '').trim();
  const month = period(get('period')),
    id = get('store'),
    agent = get('agent'),
    renewal = get('renewal');
  const values = Object.keys(fields).map((k) =>
    amount(get(k), k === 'minutes' ? 44640 : k === 'hourly' ? 1e9 : 1e12),
  );
  if (!month || !agent || agent.length > 60 || !Object.hasOwn(types, renewal) || values.includes(null))
    redirect('/admin/pilot?invalid=1');
  const ok = await withTenant(c, async (db) => {
    if (
      !(await amOperator(db)) ||
      !(await operatorStores(db, get('query') || null)).some((s) => s.id === id && !s.is_demo)
    )
      return false;
    await db.query(
      `insert into public.service_months(store_id,period,agent,earned,marketing,other_cost,minutes,hourly,renewal,pilot)
values($1,$2,$3,$4,$5,$6,$7,$8,$9,$10) on conflict(store_id,period) do update set agent=excluded.agent,earned=excluded.earned,marketing=excluded.marketing,other_cost=excluded.other_cost,minutes=excluded.minutes,hourly=excluded.hourly,renewal=excluded.renewal,pilot=excluded.pilot`,
      [id, month + '-01', agent, ...values, renewal, get('pilot') === 'on'],
    );
    return true;
  });
  if (!ok) notFound();
  redirect(
    '/admin/pilot?' + new URLSearchParams({ month, q: get('query'), saved: '1', hours: get('hours') }),
  );
}
export default async function Pilot({ searchParams }: { searchParams: Promise<Record<string, string>> }) {
  const c = await getSessionClaims('/admin/pilot');
  if (!c) redirect('/');
  const sp = await searchParams,
    month = period(String(sp.month)) ?? businessToday().slice(0, 7),
    q = String(sp.q ?? '')
      .trim()
      .slice(0, 80),
    hours = amount(toLatinDigits(sp.hours), 744);
  const data = await withTenant(c, async (db) => {
    if (!(await amOperator(db))) return null;
    const stores = (await operatorStores(db, q || null)).filter((s) => !s.is_demo);
    const ids = stores.map((s) => s.id);
    const rows = (
      await db.query<Ledger>(
        'select * from public.service_months where period=$1 and store_id=any($2::uuid[])',
        [month + '-01', ids],
      )
    ).rows;
    const stats = (
      await db.query(
        `select seller_id,count(distinct day) filter(where day>=$1::date)::int days,
        count(distinct day) filter(where day>=$1::date-28 and day<$1::date)::int previous_days,
        min(day) filter(where result='helpful')-min(day) as delay,
        count(*) filter(where day>=$1::date and result='helpful') useful,
        count(*) filter(where day>=$1::date and result='blocked') blocked,
        min(day) filter(where day>=$1::date and result='helpful')::text first from public.growth_steps where seller_id=any($2::uuid[]) and day<$1::date+interval '1 month' group by seller_id`,
        [month + '-01', ids],
      )
    ).rows;
    const evidenceRows=(await db.query("select to_regprocedure('app.pilot_evidence(uuid[],date)') ready")).rows[0].ready?
      (await db.query(`select * from app.pilot_evidence($1,least(($2::date+interval '1 month')::date,$3::date+1))`,[ids,month+'-01',businessToday()])).rows:[];
    const metrics = stores.map((s) => {
      const h = stats.find((x) => x.seller_id === s.id);
      return {
        events:evidenceRows.find(x=>x.store_id===s.id),
        store_id: s.id,
        minutes: s.service_minutes?.[month] ?? null,
        starts: s.service_terms?.[month]?.starts ?? 0,
        renewals: s.service_terms?.[month]?.renewals ?? 0,
        active_days: h?.days ?? 0,
        previous_days: h?.previous_days ?? 0,
        delay: h?.delay ?? null,
      };
    });
    return { stores, rows, stats, metrics };
  });
  if (!data) notFound();
  const { stores, rows, stats, metrics } = data,
    cohort = metrics.filter((m) => rows.some((r) => r.pilot && r.store_id === m.store_id)),
    delays = cohort.flatMap((m) => (m.delay == null ? [] : [m.delay])),
    p = portfolio(rows),
    pilot = rows.filter((r) => r.pilot),
    pilotStats = stats.filter((s) => s.days > 0 && pilot.some((r) => r.store_id === s.seller_id));
  return (
    <main className="shell">
      <h1>اقتصاد اشتراک و پایلوت</h1>
      <Link href="/admin">مدیریت سرویس</Link>
      {sp.invalid && <p role="alert">ماه و مقادیر صحیح غیرمنفی را بررسی کنید.</p>}
      {sp.saved && <p role="status">اطلاعات ماه ذخیره شد.</p>}
      <form>
        <label>
          بازه گزارش ماهانه
          <select name="month" defaultValue={month}>{Array.from({length:61},(_,i)=>{
 const [y,m]=month.split('-').map(Number),d=new Date(Date.UTC(y,m-1+12-i,1)),to=new Date(Date.UTC(y,m+12-i,0));
 return <option key={i} value={d.toISOString().slice(0,7)}>{faDate(d.toISOString().slice(0,10))} تا {faDate(to.toISOString().slice(0,10))}</option>
})}</select>
        </label>
        <label>
          جستجوی فروشگاه
          <input name="q" maxLength={80} defaultValue={q} />
        </label>
        <label>
          ظرفیت ماهانه هر مربی به ساعت
          <input inputMode="numeric" name="hours" defaultValue={hours ?? ''} />
        </label>
        <button className="btn">نمایش</button>
      </form>
      <section className="card card-body">
        <h2>
          پوشش ثبت · {n(rows.length)} از {n(stores.length)} فروشگاه
        </h2>
        <p>
          فقط نتایج همین فهرست، حداکثر ۲۰۰ مورد، بدون فروشگاه نمونه. برای ماه جاری ارقام تا امروز را ثبت کنید.
          مبالغ تومان هستند. پرداخت خارج از اپ انجام می‌شود.
        </p>
        <Link href="/kimia-team">تعیین ظرفیت واقعی هر مربی در مدیریت تیم</Link>
        {rows.length > 0 && (
          <>
            <p>
              درآمد {faToman(p.earned)} · هزینه {faToman(p.cost)} · مانده {faToman(p.net)} · تمدید{' '}
              {p.due ? n(p.renewed) + ' از ' + n(p.due) + ' تصمیم قطعی' : 'بدون تصمیم قطعی'}
            </p>
            {Array.from(p.loads).map(([name, min]) => (
              <p key={name}>
                {name} · {n(min)} دقیقه {hours != null && min > hours * 60 ? ' · بیش از ظرفیت ثبت‌شده' : ''}
              </p>
            ))}
          </>
        )}
        <p>
          شروع تمدید بر اساس دوره‌های ثبت‌شده در این ماه · {n(metrics.filter((m) => m.renewals > 0).length)}{' '}
          فروشگاه. تاریخ شروع دوره ملاک است و با روز دریافت پول ممکن است تفاوت داشته باشد.
        </p>
        <h2>پایلوت · {n(pilot.length)} فروشگاه</h2>
        <p>
          {n(cohort.filter((m) => m.previous_days && m.active_days).length)} فروشگاه با ثبت در ۲۸ روز قبل و
          ماه انتخابی ·{' '}
          {delays.length
            ? 'میانگین فاصله اولین ثبت رشد تا اولین بازخورد مفید مالک ' +
              n(delays.reduce((a, b) => a + b, 0) / delays.length) +
              ' روز برای ' +
              n(delays.length) +
              ' فروشگاه'
            : 'زمان اولین بازخورد مفید نامشخص'}{' '}
          ·{n(pilotStats.length)} فروشگاه با ثبت اقدام · {n(pilotStats.filter((s) => s.first).length)} با
          گزارش مفید مالک · {n(pilot.filter((s) => s.renewal === 'renewed').length)} تمدید. این اعداد اثر قطعی
          بر فروش را نشان نمی‌دهند.
        </p>
      </section>
      {stores.map((s) => {
        const r = rows.find((x) => x.store_id === s.id),
          measured = metrics.find((m) => m.store_id === s.id),
          a = stats.find((x) => x.seller_id === s.id);
        const left = s.ends_at
          ? Math.ceil((Date.parse(s.ends_at) - Date.parse(businessToday())) / 86400000)
          : null;
        return (
          <details className="card card-body" key={s.id}>
            <summary>
              {s.name} · {r ? faToman(portfolio([r]).net) : 'هزینه نامشخص'}
              {!s.invoices_30d ? ' · بدون فاکتور در ۳۰ روز اخیر' : ''}
              {left != null && left <= 14 ? ' · بررسی پایان دوره' : ''}
            </summary>
            <p>
              وضعیت فعلی · {n(s.invoices_30d)} فاکتور در ۳۰ روز اخیر · پایان دوره{' '}
              {s.ends_at ? faDate(s.ends_at) : 'نامشخص'}
            </p>
            {measured?.events&&<p>تا پایان بازه · {Object.entries({started:'شروع همکاری',first_sale:'اولین فروش معتبر',opened:'باز شدن گزارش',external_delivery:'تحلیل بیرون اپ',received:'اعلام دریافت',useful:'تأیید مفید بودن گزارش',acted:'اعلام اولین اقدام',first_result:'اولین نتیجه ثبت‌شده برنامه'}).map(([k,title])=><span key={k}>{title} {measured.events[k]?faDate(measured.events[k]):'ثبت نشده'} · </span>)} باز شدن صفحه، اثبات مفید بودن گزارش یا اثر مالی نیست.</p>}
            <p>
              ماه انتخابی · {n(a?.days ?? 0)} روز ثبت · {n(a?.blocked ?? 0)} مانع · {n(a?.useful ?? 0)} گزارش
              مفید {a?.first && ' · اولین بازخورد مفید ماه ' + faDate(a.first)}
            </p>
            <p>
              زمان حضور مربی در بازدیدهای بسته‌شده ·{' '}
              {measured?.minutes == null ? 'ثبت نشده' : n(measured.minutes) + ' دقیقه'} · شروع تمدید{' '}
              {n(measured?.renewals ?? 0)} بار
            </p>
            <p>زمان حضور لزوماً زمان کار نیست. قبل از ذخیره، تماس‌ها و زمان واقعی را بررسی کن.</p>
            <form action={save}>
              <input type="hidden" name="store" value={s.id} />
              <input type="hidden" name="query" value={q} />
              <input type="hidden" name="period" value={month} />
              <input type="hidden" name="hours" value={hours ?? ''} />
              <label>
                شناسه ثابت مربی
                <input
                  required
                  maxLength={60}
                  name="agent"
                  defaultValue={r?.agent ?? s.support?.name ?? ''}
                />
              </label>
              {(Object.keys(fields) as (keyof typeof fields)[]).map((k) => (
                <label key={k}>
                  {fields[k]}
                  <input
                    required
                    name={k}
                    inputMode="numeric"
                    defaultValue={r?.[k] ?? ''}
                  />
                </label>
              ))}
              <label>
                وضعیت ماه
                <select
                  name="renewal"
                  required
                  defaultValue={
                    r?.renewal ?? (measured?.renewals ? 'renewed' : measured?.starts ? 'new' : '')
                  }
                >
                  <option value="">انتخاب کنید</option>
                  {Object.entries(types).map(([v, l]) => (
                    <option key={v} value={v}>
                      {l}
                    </option>
                  ))}
                </select>
              </label>
              <label>
                <input name="pilot" type="checkbox" defaultChecked={r?.pilot} />
                عضو پایلوت این ماه
              </label>
              <button className="btn btn-primary">ذخیره دوره از {faDate(month+'-01')}</button>
            </form>
          </details>
        );
      })}
    </main>
  );
}
