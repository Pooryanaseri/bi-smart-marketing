import Link from 'next/link';
import { Details, Finding, Findings } from '../finding';
import { redirect } from 'next/navigation';
import { getSessionClaims } from '@/lib/auth';
import { withTenant } from '@/lib/db';
import { analyticsAsOf } from '@/lib/as-of';
import { faDate, faDec, faInt, faTomanCompact } from '@/lib/format';
import { isoToJalali } from '@/lib/jalali.mjs';
import { addDays, getUpcoming, isApproximate, type UpcomingEvent } from '@/modules/calendar';
import { addOccasionsAction, shiftEventAction } from '../actions';

export const dynamic = 'force-dynamic';

const TYPE_FA: Record<string, string> = { holiday: 'مناسبت', promotion: 'حراج', seasonal: 'فصلی', other: 'سایر' };
const WIN_FA = { week_3: '۳ هفته قبل', week_2: '۲ هفته قبل', week_1: 'هفته آخر', event: 'خود مناسبت' } as const;

function Hint({ e }: { e: UpcomingEvent }) {
  if (!e.last) return <span className="muted">سال گذشته داده‌ای نیست</span>;
  if (!e.last.had_sales) return <span className="muted">سال گذشته در این بازه فروشی ثبت نشده</span>;
  const lead = e.last.suggested_start_days_before;
  const start = lead ? addDays(e.event_date, -lead) : null;
  return (
    <div style={{ display: 'grid', gap: 4 }}>
      <span>{lead ? <strong>شروع کمپین حدود {faInt(lead)} روز قبل ({faDate(start!)})</strong> : 'سال گذشته افزایش معناداری پیش از این مناسبت دیده نشد؛ دلیلی برای شروع زودتر نیست.'}</span>
      {e.last.windows && (
        <span className="muted">سال گذشته ({faDate(e.last.last_occasion)}) نسبت به روزهای عادی ({faTomanCompact(e.last.baseline_daily_revenue)} در روز):{' '}
          {(['week_3', 'week_2', 'week_1', 'event'] as const).filter((k) => e.last!.windows![k]).map((k) => {
            const w = e.last!.windows![k];
            return `${WIN_FA[k]} ${w.change_pct == null ? '—' : `${w.change_pct > 0 ? '⁦+' : '⁦'}${faDec(w.change_pct)}٪⁩`}${w.significant ? ' (معنادار)' : ''}`;
          }).join(' · ')}
        </span>
      )}
    </div>
  );
}

/** Occasions calendar: what is coming and when to start, from last year's sales around the same occasion. */
export default async function CalendarPage({ searchParams }: { searchParams: Promise<{ added?: string }> }) {
  const claims = await getSessionClaims();
  if (!claims) redirect('/');
  const { added } = await searchParams;
  const asOf = analyticsAsOf();
  const owner = claims.seller_role === 'owner';
  const events = await withTenant(claims, (db) => getUpcoming(db, asOf));
  const jy = isoToJalali(asOf).jy;
  // only occasions that raised sales measurably last year (a start lead exists only for a significant rise), in the next 60 days
  const soon = events.filter((e) => e.days_left <= 60 && e.last?.had_sales && e.last.suggested_start_days_before).slice(0, 3);

  return (
    <main className="shell">
      <header className="topbar">
        <div>
          <h1>تقویم مناسبت‌ها</h1>
          <div className="muted">یک سال آینده از {faDate(asOf)} · زمان پیشنهادی شروع از فروش واقعی سال گذشته</div>
        </div>
        <div className="topbar-actions"><Link href="/today" className="btn">امروز چه کنم؟</Link><Link href="/" className="btn">داشبورد</Link></div>
      </header>

      {added != null && <p className="notice" role="status">{Number(added) ? `${faInt(Number(added))} مناسبت به تقویم اضافه شد.` : 'همه مناسبت‌های این سال از قبل در تقویم بودند.'}</p>}

      <Findings id="find-h" empty="در ۶۰ روز آینده مناسبتی نیست که سال گذشته فروش را به‌طور معنادار بالا برده باشد.">
        {soon.map((e) => {
          const lead = e.last!.suggested_start_days_before!;
          const start = addDays(e.event_date, -lead);
          const best = (['week_3', 'week_2', 'week_1', 'event'] as const).map((k) => e.last!.windows?.[k]).filter((w) => w?.significant && w.change_pct != null)
            .sort((a, b) => b!.change_pct! - a!.change_pct!)[0];
          return (
            <Finding key={e.id} tone="good" title={`${e.title}: ${e.days_left > 0 ? `${faInt(e.days_left)} روز مانده` : 'جاری'}`}
              data={`سال گذشته (${faDate(e.last!.last_occasion)})${best ? ` فروش تا ${faDec(best.change_pct)}٪ بالاتر از روزهای عادی بود` : ''}`}
              analysis={`این افزایش تصادفی نبود و از حدود ${faInt(lead)} روز قبل شروع شد.`}
              action={e.days_left > lead ? `کمپین را از ${faDate(start)} شروع کنید و موجودی را پیش از آن تأمین کنید` : 'زمان شروع رسیده است؛ کمپین را همین حالا آماده کنید'} />
          );
        })}
      </Findings>

      <Details id="up-h" title="پیش رو" extra={<><span className="muted">{faInt(events.length)} رویداد</span></>}>
        {events.length === 0 ? <p className="notice">رویدادی در تقویم نیست. مناسبت‌های ایرانی را از فرم زیر اضافه کنید.</p> : (
          <div className="card"><div className="table-wrap"><table>
            <thead><tr><th>رویداد</th><th>تاریخ</th><th className="num">مانده</th><th>چه زمانی شروع کنیم؟</th></tr></thead>
            <tbody>{events.map((e) => (
              <tr key={e.id}><td>{e.title} <span className="muted">· {TYPE_FA[e.type] ?? e.type}</span></td>
                <td className="wrap">{faDate(e.event_date)}{e.end_date ? ` تا ${faDate(e.end_date)}` : ''}
                  {isApproximate(e.title) && <>
                    <div className="muted">قمری؛ ممکن است یک روز با تقویم رسمی فرق کند</div>
                    {owner && <div className="inline-form">
                      <form action={shiftEventAction}><input type="hidden" name="id" value={e.id} /><input type="hidden" name="days" value="-1" />
                        <button className="btn" type="submit" aria-label={`${e.title}: یک روز زودتر`}>یک روز زودتر</button></form>
                      <form action={shiftEventAction}><input type="hidden" name="id" value={e.id} /><input type="hidden" name="days" value="1" />
                        <button className="btn" type="submit" aria-label={`${e.title}: یک روز دیرتر`}>یک روز دیرتر</button></form>
                    </div>}
                  </>}</td>
                <td className="num">{e.days_left > 0 ? `${faInt(e.days_left)} روز` : 'جاری'}</td>
                <td className="wrap"><Hint e={e} /></td></tr>
            ))}</tbody>
          </table></div></div>
        )}
        <p className="muted">پیشنهاد زمان شروع یعنی سال گذشته در همان هفته‌ها فروش روزانه با اطمینان ۹۵٪ از روزهای عادی بیشتر بوده است. متن پیام فقط وقتی مهلت یا فوریت دارد که به همین رویداد واقعی وصل باشد؛ فوریت ساختگی ممنوع است.</p>
      </Details>

      {owner && (
        <Details id="add-h" title="افزودن مناسبت‌های ایرانی">
          <form action={addOccasionsAction} className="inline-form">
            <label htmlFor="year">سال شمسی</label>
            <select id="year" name="year" defaultValue={String(jy)}>
              {[jy, jy + 1].map((y) => <option key={y} value={y}>{faInt(y).replace(/٬/g, '')}</option>)}
            </select>
            <button type="submit" className="btn">افزودن</button>
          </form>
          <p className="muted">
            خورشیدی: نوروز، چهارشنبه‌سوری، روز معلم، بازگشایی مدارس، بلک فرایدی، شب یلدا و سپندارمذگان.
            قمری: روز مادر، روز پدر، مبعث، نیمه شعبان، ماه رمضان، عید فطر، عید قربان، عید غدیر، و تاسوعا و عاشورا (برای اینکه پیام تبلیغاتی در آن برنامه‌ریزی نشود).
            تاریخ قمری محاسبه‌شده است و ممکن است یک روز با تقویم رسمی فرق کند؛ با دکمه‌های کنار هر رویداد اصلاحش کنید. تکراری اضافه نمی‌شود.
          </p>
        </Details>
      )}
    </main>
  );
}
