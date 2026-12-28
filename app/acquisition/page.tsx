
import Priority from './priority';
import {capacityFor,storeGoal} from '@/modules/acquisition/daily';

import {currentPlan,installed} from '@/modules/acquisition/plan';
import Link from 'next/link';
import { Details, Finding, Findings } from '../finding';
import { redirect } from 'next/navigation';
import { getSessionClaims } from '@/lib/auth';
import { withTenant } from '@/lib/db';
import { analyticsAsOf } from '@/lib/as-of';
import { faDate, faDec, faInt, faPct, faTomanCompact } from '@/lib/format';
import { CHANNEL_FA, CHANNELS, getAcquisitionReport, listSpend, recentJalaliMonths } from '@/modules/acquisition';
import { acquisitionSpendAction, deleteAcquisitionSpendAction } from '../actions';
import { FilterLink } from '../filter-link';

export const dynamic = 'force-dynamic';

const MONTH_FA = ['فروردین', 'اردیبهشت', 'خرداد', 'تیر', 'مرداد', 'شهریور', 'مهر', 'آبان', 'آذر', 'دی', 'بهمن', 'اسفند'];
const DAYS = [30, 90, 180, 365];
// fixed messages by key: the page never shows text taken from the URL
const ERR: Record<string, string> = {
  channel: 'کانال جذب را از فهرست انتخاب کنید.',
  month: 'ماه را از فهرست انتخاب کنید.',
  amount: 'مبلغ باید عدد صحیح نامنفی (تومان) باشد.',
};

/** LTV/CAC in plain words (a common rule of thumb, not a law). */
function verdict(ltvCac: number | null): { text: string; tone: string } {
  if (ltvCac === null) return { text: '—', tone: '' };
  if (ltvCac >= 3) return { text: 'سودآور', tone: 'success' };
  if (ltvCac >= 1) return { text: 'مرزی', tone: 'warning' };
  return { text: 'زیان‌ده', tone: 'danger' };
}

/** Where customers come from, what winning them costs (CAC) and what they are worth (migration 0079). */
export default async function AcquisitionPage({ searchParams }: { searchParams: Promise<{ days?: string; err?: string; ok?: string }> }) {
  const claims = await getSessionClaims('/acquisition');
  if (!claims) redirect('/');
  const owner = claims.seller_role === 'owner';
  const sp = await searchParams;
  const days = DAYS.includes(Number(sp.days)) ? Number(sp.days) : 90;
  const asOf = analyticsAsOf();
  const { rows, spend, info } = await withTenant(claims, async (db) => ({
    info:owner&&await installed(db)?{b:await capacityFor(db,asOf,await storeGoal(db,asOf)),active:!!(await currentPlan(db,asOf))}:null,rows: await getAcquisitionReport(db, asOf, days), spend: await listSpend(db),
  }));
  const total = rows.reduce((a, r) => ({ news: a.news + r.new_customers, spend: a.spend + r.spend }), { news: 0, spend: 0 });
  const unknown = rows.find((r) => r.channel === 'unknown')?.new_customers ?? 0;
  const months = recentJalaliMonths(asOf, 12);
  const err = ERR[sp.err ?? ''] ?? null;
  // a channel is judged only on 10+ new customers with spend entered; between 1 and 3 times its cost is not a finding
  const judged = rows.filter((r) => r.channel !== 'unknown' && r.spend > 0 && r.new_customers >= 10 && r.ltv_cac != null && r.avg_clv != null && r.cac != null);

  const bad = judged.filter((r) => r.ltv_cac! < 1), good = judged.filter((r) => r.ltv_cac! >= 3);

  return (
    <main className="shell">
      <header className="topbar">
        <div>
          <h1>جذب مشتری و هزینه جذب</h1>
          <div className="muted">مشتریانی که اولین خرید معتبرشان در {faInt(days)} روز تا {faDate(asOf)} بوده</div>
        </div>
        <div className="topbar-actions">
          <nav className="seg-control" aria-label="بازه">
            {DAYS.map((d) => (
              <FilterLink key={d} href={`/acquisition?days=${d}`} className={`btn${d === days ? ' btn-primary' : ''}`} aria-current={d === days ? 'page' : undefined}>{faInt(d)} روز</FilterLink>
            ))}
          </nav>
          <Link href="/kpi" className="btn">عددهای مهم</Link>
        </div>
      </header>
      {owner && <section className="card card-body" style={{display:"grid",gap:12}}>
        <h2>از معرفی تا خرید</h2>
        <Link className="btn btn-primary" href="/#daily">کار امروز فروشگاه</Link>
        <Link href="/follow-ups">پیگیری مشتریان و موعدها</Link>
        <Link href="/acquisition/hub">ساخت صفحه، معرفی و همکاری</Link>
        <Link href="/content">محتوا و پیام‌ها</Link>
        <Link href="/acquisition/outreach">آزمایش جذب مخاطب تازه</Link>
        <Link href="/acquisition/plan">برنامه و بودجه جذب</Link>
        <Link href="/value">نتیجه جذب و فروش</Link>
        {info&&<Priority info={info.b} active={info.active}/>}
      </section>}

      <p>کانال‌ها بر اساس منبع آشنایی ثبت‌شده مقایسه می‌شوند. برای بررسی تماس‌های بعدی و مقایسه با گروه بدون پیام، <Link href="/acquisition/hub">مرکز جذب</Link> را ببینید.</p>
      <Findings id="find-h" empty="برای قضاوت درباره کانال‌ها هنوز داده کافی نیست (دست‌کم ۱۰ مشتری جدید و هزینه ثبت‌شده برای هر کانال).">
        {[
          ...bad.map((r) => (
            <Finding key={r.channel} tone="bad" title={`${CHANNEL_FA[r.channel]}: بیشتر از ارزشش خرج دارد`}
              data={`${faInt(r.new_customers)} مشتری جدید با ${faTomanCompact(r.spend)} هزینه`}
              analysis={`جذب هر مشتری ${faTomanCompact(r.cac)} خرج داشته، ولی هر مشتری در عمرش حدود ${faTomanCompact(r.avg_clv)} سود می‌دهد.`}
              action="ابتدا ثبت منبع و هزینه را بررسی کنید و سقف آزمایشی بگذارید"
              value={`برآورد زیان ${faTomanCompact((r.cac! - r.avg_clv!) * r.new_customers)} در این بازه`} />
          )),
          ...good.map((r) => (
            <Finding key={r.channel} tone="good" title={`${CHANNEL_FA[r.channel]}: سودآور است`}
              data={`${faInt(r.new_customers)} مشتری جدید با ${faTomanCompact(r.spend)} هزینه`}
              analysis={`هر مشتری حدود ${faDec(r.ltv_cac)} برابر هزینه جذبش سود می‌دهد.`}
              action="پیش از افزایش بودجه، اثر یک آزمایش محدود را بسنجید"
              value={`برآورد سود ${faTomanCompact((r.avg_clv! - r.cac!) * r.new_customers)} از مشتری‌های این بازه`} />
          )),
          total.news >= 10 && unknown / total.news >= 0.3 && (
            <Finding key="unknown" tone="warn" title="منبع بیشتر مشتری‌های جدید معلوم نیست"
              data={`${faInt(unknown)} مشتری از ${faInt(total.news)} مشتری جدید`}
              analysis="تا منبع معلوم نباشد، نمی‌شود گفت کدام تبلیغ می‌ارزد."
              action="هنگام ثبت مشتری بپرسید از کجا آشنا شده (یا کانال جذب را در فایل ورود بگذارید)" />
          ),
        ]}
      </Findings>

      <Details id="ch-h" title="هر کانال چقدر می‌ارزد؟" extra={<><span className="muted">{faInt(total.news)} مشتری جدید · هزینه {faTomanCompact(total.spend)}{total.news > 0 && total.spend > 0 ? ` · CAC کل ${faTomanCompact(total.spend / total.news)}` : ''}</span></>}>
        <div className="card"><div className="table-wrap"><table className="table-stack">
          <thead><tr><th>کانال</th><th className="num">مشتری جدید</th><th className="num">هزینه</th><th className="num">هزینه جذب هر مشتری</th>
            <th className="num">ارزش عمر مشتری</th><th className="num">ارزش ÷ هزینه جذب</th><th className="num">برگشت هزینه تا امروز</th><th>نتیجه</th></tr></thead>
          <tbody>
            {rows.length === 0 && <tr><td colSpan={8} className="muted">در این بازه مشتری جدید یا هزینه جذبی ثبت نشده است.</td></tr>}
            {rows.map((r) => {
              const v = verdict(r.ltv_cac);
              return (
                <tr key={r.channel}>
                  <td>{CHANNEL_FA[r.channel]}</td>
                  <td className="num">{faInt(r.new_customers)}</td>
                  <td className="num">{faTomanCompact(r.spend)}{r.referral_rewards > 0 && <div className="muted" style={{ fontSize: 12 }}>پاداش معرفی {faTomanCompact(r.referral_rewards)}</div>}</td>
                  <td className="num">{r.cac === null ? '—' : faTomanCompact(r.cac)}</td>
                  <td className="num">{r.avg_clv === null ? '—' : faTomanCompact(r.avg_clv)}</td>
                  <td className="num">{r.ltv_cac === null ? '—' : faDec(r.ltv_cac)}</td>
                  <td className="num">{r.payback === null ? '—' : faPct(r.payback)}</td>
                  <td>{v.tone ? <span className={`badge ${v.tone}`}>{v.text}</span> : v.text}</td>
                </tr>
              );
            })}
          </tbody>
        </table></div></div>
        <p className="muted">
          هزینه جذب هر مشتری = هزینه جذب ÷ مشتریان جدید. هزینه محل‌های جدید را فقط در گزارش هر محل ثبت کنید. مبلغ آن‌ها در تاریخ انتشار خودکار وارد این گزارش می‌شود. برای مسیرهای قدیمی، روش قبلی حفظ شده است. سایر هزینه‌ها = مبلغ‌هایی که پایین ثبت می‌کنید (به نسبت روزهای مشترک با بازه) + پاداش‌های برنامه معرفی.
          ارزش عمر مشتری با سود واقعی پس از هزینه‌های خدمت‌رسانی است (<Link href="/settings#cost-h">تنظیم هزینه‌ها</Link>).
          قاعده سرانگشتی: ارزش ÷ هزینه جذب از ۳ به بالا سودآور، ۱ تا ۳ مرزی، زیر ۱ زیان‌ده. «برگشت هزینه» سهمی از هزینه جذب است که سود واقعی این مشتریان تا امروز جبران کرده.
          {unknown > 0 && ` منبع ${faInt(unknown)} مشتری جدید نامعلوم است: ستون «کانال جذب» یا utm_source را در فایل ورود مشتری بگذارید، یا در صفحه هر مشتری اصلاح کنید؛ سفارش‌های ووکامرس منبع را خودشان می‌آورند.`}
        </p>
      </Details>

      <section className="section" aria-labelledby="spend-h">
        <div className="section-head"><h2 id="spend-h">سایر هزینه‌های جذب هر ماه</h2></div>
        <div className="card"><div className="card-body">
          {err && <p className="notice danger-notice" role="alert">{err}</p>}
          {sp.ok === 'spend' && <p className="notice" role="status">ثبت شد.</p>}
          {owner ? (
            <form action={acquisitionSpendAction} className="inline-form">
              <label>کانال
                <select name="channel" required defaultValue="instagram">
                  {CHANNELS.filter((c) => c !== 'referral').map((c) => <option key={c} value={c}>{CHANNEL_FA[c]}</option>)}
                </select>
              </label>
              <label>ماه
                <select name="month" required>
                  {months.map((m) => <option key={`${m.jy}-${m.jm}`} value={`${m.jy}-${m.jm}`}>{MONTH_FA[m.jm - 1]} {faInt(m.jy).replace(/٬/g, '')}</option>)}
                </select>
              </label>
              <label>مبلغ (تومان)<input name="amount" inputMode="numeric" required /></label>
              <label>یادداشت<input name="note" maxLength={200} placeholder="مثلاً تبلیغ پیج‌ها" /></label>
              <button type="submit" className="btn">ثبت</button>
            </form>
          ) : <p className="muted">فقط مالک فروشگاه هزینه جذب را ثبت می‌کند.</p>}
          <p className="muted">پاداش‌های معرفی خودکار حساب می‌شوند. ثبت دوباره همان کانال و ماه مبلغ قبلی را جایگزین می‌کند. هر تغییر در ثبت ممیزی است.</p>
          <div className="table-wrap"><table className="table-stack">
            <thead><tr><th>کانال</th><th>دوره</th><th className="num">مبلغ</th><th>یادداشت</th>{owner && <th />}</tr></thead>
            <tbody>
              {spend.length === 0 && <tr><td colSpan={owner ? 5 : 4} className="muted">هنوز هزینه‌ای ثبت نشده است.</td></tr>}
              {spend.map((s) => (
                <tr key={s.id}>
                  <td>{CHANNEL_FA[s.channel]}</td>
                  <td>{faDate(s.period_start)} تا {faDate(s.period_end)}</td>
                  <td className="num">{faTomanCompact(s.amount)}</td>
                  <td className="wrap">{s.note ?? ''}</td>
                  {owner && <td><form action={deleteAcquisitionSpendAction}><input type="hidden" name="id" value={s.id} /><button type="submit" className="btn">حذف</button></form></td>}
                </tr>
              ))}
            </tbody>
          </table></div>
        </div></div>
      </section>
    </main>
  );
}
