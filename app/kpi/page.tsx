import Link from 'next/link';
import { redirect } from 'next/navigation';
import { getSessionClaims } from '@/lib/auth';
import { withTenant } from '@/lib/db';
import { analyticsAsOf } from '@/lib/as-of';
import { faDate, faDec, faInt, faPct, faTomanCompact } from '@/lib/format';
import { Details, Finding, Findings } from '../finding';
import { getFeedbackSummary, getIdentifiedRate, getKpiSummary, getRealSales, realGrowth, KPI_DEF_FA, RECORDER_FA, KPI_LABEL, LOWER_IS_BETTER, type KpiSection, type KpiValue, reasonFa, SECTION_META } from '@/modules/kpi';
import { judge, type Tone } from '@/lib/explain.mjs';
import { FilterLink } from '../filter-link';

export const dynamic = 'force-dynamic';

const PERIODS = [7, 30, 90];
const SECTIONS: KpiSection[] = ['profit', 'sales', 'customer', 'inventory', 'suggestions', 'referral', 'operational'];

function show(v: KpiValue, name = ''): string {
  if (!v.available || v.value === null) return '—';
  const n = Number(v.value);
  switch (v.unit) {
    case 'toman': return faTomanCompact(n);
    case 'ratio': return name === 'campaign_roi' ? `${faDec(n)} برابر` : faPct(n);
    case 'days': return `${faDec(n)} روز`;
    case 'hours': return `${faDec(n)} ساعت`;
    case 'items': return `${faDec(n)} قلم`;
    case 'units_per_day': return `${faDec(n)} در روز`;
    case 'score_0_100': return `${faDec(n)} از ۱۰۰`;
    case 'lift': return faDec(n);
    case 'ms': return `${faInt(n)} میلی‌ثانیه`;
    case 'psi': return `${faDec(n)}${n >= 0.2 ? ' (رانش)' : ''}`;
    default: return faInt(n);
  }
}

// groups measured on the period's invoices, so the same numbers exist for the period before; the others
// (stock, system and campaign activity) are measured as of now and have no fair "before"
const COMPARED: KpiSection[] = ['profit', 'sales', 'customer'];
// fewer days between purchases and a cheaper new customer are better too
const LOWER_TOO = new Set(['avg_interpurchase_days', 'cac']);
const label = (sec: KpiSection, name: string) => KPI_LABEL[`${sec}.${name}`] ?? KPI_LABEL[name] ?? name;

/** The number against the period before it, in words, coloured by whether that is good for the store. */
function verdict(name: string, v: KpiValue, prev: KpiValue | undefined, vs: string): { tone: Tone; text: string } | null {
  if (!prev || !v.available || !prev.available || v.value === null || prev.value === null) return null;
  if (!['toman', 'ratio', 'days', 'items', 'count', 'score_0_100', undefined, null, ''].includes(v.unit as string) && v.unit !== 'units_per_day') return null;
  return judge(v.value, prev.value, { lowerIsBetter: LOWER_IS_BETTER.has(name) || LOWER_TOO.has(name), kind: v.unit === 'ratio' && name !== 'campaign_roi' ? 'ratio' : 'amount', vs });
}

function Tile({ sec, name, v, cmp }: { sec: KpiSection; name: string; v: KpiValue; cmp?: { tone: Tone; text: string } | null }) {
  return (
    <div className={`kpi kpi-tile${v.available ? '' : ' unavailable'}${cmp ? ` judged-${cmp.tone}` : ''}`}>
      <div className="kpi-label">{label(sec, name)}</div>
      <div className="kpi-value">{show(v, name)}</div>
      {cmp && <div className={`verdict verdict-${cmp.tone}`}>{cmp.tone === 'good' ? '▲ ' : cmp.tone === 'bad' ? '▼ ' : ''}{cmp.text}</div>}
      {v.available ? (
        <details className="evidence">
          <summary>چطور محاسبه شد</summary>
          <p className="kpi-def">{KPI_DEF_FA[`${sec}.${name}`] ?? KPI_DEF_FA[name] ?? v.definition}</p>
          {v.evidence && Object.keys(v.evidence).length > 0 && (
            <ul>{Object.entries(v.evidence).map(([k, x]) => (
              <li key={k}><bdi dir="ltr">{k}</bdi>: {typeof x === 'number' || (typeof x === 'string' && /^-?\d+(\.\d+)?$/.test(x)) ? faDec(x as number) : <bdi dir="ltr">{JSON.stringify(x)}</bdi>}</li>
            ))}</ul>
          )}
        </details>
      ) : (
        <div className="kpi-note">{reasonFa(v.reason)}</div>
      )}
    </div>
  );
}

export default async function KpiPage({ searchParams }: { searchParams: Promise<{ days?: string }> }) {
  const claims = await getSessionClaims('/kpi');
  if (!claims) redirect('/');
  const { days: d } = await searchParams;
  const days = PERIODS.includes(Number(d)) ? Number(d) : 30;
  const asOf = analyticsAsOf();
  const prevAsOf = new Date(Date.parse(`${asOf}T12:00:00Z`) - days * 864e5).toISOString().slice(0, 10);
  // three independent reads on their own connections, at the same time (none waits on another while holding its
  // connection): the period, the period before, and the rest — the page takes the longest of them, not their sum
  const [k, kp, { idr, real, fb }] = await Promise.all([
    withTenant(claims, (db) => getKpiSummary(db, asOf, days)),
    withTenant(claims, (db) => getKpiSummary(db, prevAsOf, days, true)),
    withTenant(claims, async (db) => ({ idr: await getIdentifiedRate(db, asOf), real: await getRealSales(db, asOf), fb: await getFeedbackSummary(db) })),
  ]);
  const vs = `${faInt(days)} روز قبل از آن`;
  // per group: each number judged, then the group's verdict in one line (how many better, how many worse, the biggest)
  const judged = Object.fromEntries(SECTIONS.map((sec) => [sec, Object.fromEntries(Object.entries(k[sec]).map(([name, v]) =>
    [name, COMPARED.includes(sec) ? verdict(name, v, kp[sec]?.[name], vs) : null]))])) as Record<KpiSection, Record<string, { tone: Tone; text: string } | null>>;
  const groupLine = (sec: KpiSection) => {
    if (!COMPARED.includes(sec)) return 'وضعیت امروز؛ مقایسه با گذشته ندارد';
    const list = Object.entries(judged[sec]).filter(([, j]) => j && (j.tone === 'good' || j.tone === 'bad')) as [string, { tone: Tone; text: string }][];
    const good = list.filter(([, j]) => j.tone === 'good'), bad = list.filter(([, j]) => j.tone === 'bad');
    if (!list.length) return `تقریباً مثل ${vs}`;
    const parts = [good.length ? `${faInt(good.length)} مورد بهتر شد` : '', bad.length ? `${faInt(bad.length)} مورد بدتر شد (${bad.slice(0, 2).map(([n]) => label(sec, n)).join('، ')})` : ''].filter(Boolean);
    return parts.join(' · ');
  };
  const growth = realGrowth(real);
  const hero = k.profit.net_profit;
  // a real-growth claim only on a price index measured in most of the year's periods
  const realOk = growth && growth.measuredPeriods >= 9;
  const lowIdr = idr.recent.invoices >= 30 && (idr.recent.rate ?? 1) < 0.6;
  const fbOk = fb.answered >= 10 && fb.average != null;

  return (
    <main className="shell">
      <header className="topbar">
        <div>
          <h1>عددهای مهم</h1>
          <div className="muted">
            {faInt(days)} روز تا {faDate(asOf)} · فقط فاکتورهای معتبر؛ سود پس از تخفیف و اعتبار خرید · فعالیت سیستم: {faInt(days)} روز اخیر
          </div>
        </div>
        <div className="topbar-actions">
          <nav className="seg-control" aria-label="بازه">
            {PERIODS.map((p) => (
              <FilterLink key={p} href={`/kpi?days=${p}`} className={`btn${p === days ? ' btn-primary' : ''}`} aria-current={p === days ? 'page' : undefined}>
                {faInt(p)} روز
              </FilterLink>
            ))}
          </nav>
          <Link href="/acquisition" className="btn">جذب مشتری</Link>
          
        </div>
      </header>

      <section className="section kpi-hero" aria-label="سود خالص دوره">
        <div className="kpi-label">سود خالص {faInt(days)} روز</div>
        <div className="hero-figure">{show(hero)}</div>
        {(() => { const j = verdict('net_profit', hero, kp.profit.net_profit, vs); return j && <div className={`verdict verdict-${j.tone}`}>{j.tone === 'good' ? '▲ ' : j.tone === 'bad' ? '▼ ' : ''}{j.text}</div>; })()}
        <div className="kpi-note">
          حاشیه ناخالص {show(k.profit.gross_margin)} · سود به‌ازای مشتری {show(k.profit.profit_per_customer)} · درآمد {show(k.sales.revenue)}
        </div>
      </section>

      <Findings id="find-h" empty="عددهای مهم نکته‌ای که کاری لازم داشته باشد ندارند.">
        {[
          realOk && (
            <Finding key="real" tone={growth!.real < 0 ? 'bad' : 'good'} title={growth!.real < 0 ? 'فروش واقعی کم شده است' : 'فروش واقعی رشد کرده است'}
              data={`فروش ۹۰ روز اخیر ${faTomanCompact(growth!.now)} · همین ۹۰ روز پارسال ${faTomanCompact(growth!.then)}`}
              analysis={`با قیمت‌های امروز، فروش پارسال ${faTomanCompact(growth!.thenReal)} می‌شد؛ پس رشد واقعی ${faPct(growth!.real)} است${growth!.nominal > 0 && growth!.real < 0 ? '، هرچند عدد فروش بالا رفته' : ''}.`}
              action={growth!.real < 0 ? 'مشتری‌های در خطر را برگردانید و کالاهایی که فروششان افتاده را بررسی کنید' : 'کاری لازم نیست'}
              link={growth!.real < 0 ? '/forecast' : undefined} />
          ),
          lowIdr && (
            <Finding key="idr" tone="warn" title="بیشتر خریدها بی‌نام ثبت می‌شود"
              data={`${faInt(idr.recent.identified)} فاکتور از ${faInt(idr.recent.invoices)} در ۹۰ روز اخیر مشتری مشخص دارد`}
              analysis="خریدار بی‌نام در هیچ کمپین، یادآوری یا باشگاه مشتریان نیست."
              action="هنگام فروش شماره همراه مشتری را بپرسید و ثبت کنید"
              value={`${faTomanCompact(idr.recent.unidentified_sales)} فروش که امروز به بازاریابی نمی‌رسد`} />
          ),
          fbOk && (fb.average! < 4 || fb.low.length > 0) && (
            <Finding key="fb" tone={fb.average! < 4 ? 'bad' : 'warn'} title="رضایت مشتریان"
              data={`${faInt(fb.answered)} پاسخ در ${faInt(fb.days)} روز اخیر · میانگین ${faDec(fb.average)} از ۵`}
              analysis={fb.low.length ? `${faInt(fb.low.length)} مشتری ناراضی بوده‌اند.` : 'میانگین رضایت کمتر از ۴ است.'}
              action="به مشتری‌های ناراضی پیام بدهید و علت را بپرسید؛ نامشان در «امروز» است" link="/" />
          ),
        ]}
      </Findings>

      <Details id="k-real" title="رشد واقعی فروش (بدون اثر تورم)" extra={<><span className="muted">شاخص قیمت از کالاهای خود فروشگاه</span></>}>
        <div className="card"><div className="card-body" style={{ display: 'grid', gap: 12 }}>
          {!growth ? <p className="muted" style={{ margin: 0 }}>برای مقایسه با پارسال هنوز یک سال فروش ثبت نشده است.</p> : (
            <p style={{ margin: 0 }}>
              فروش ۹۰ روز اخیر {faTomanCompact(growth.now)} است و همین ۹۰ روز پارسال {faTomanCompact(growth.then)}:
              {' '}رشد اسمی <b>{faPct(growth.nominal)}</b>.
              {growth.priceRise != null && <> قیمت کالاهای خودتان در این یک سال {faPct(growth.priceRise)} بالا رفته است؛ </>}
              با قیمت‌های امروز، فروش پارسال {faTomanCompact(growth.thenReal)} می‌شد، پس رشد واقعی <b>{faPct(growth.real)}</b> است.
            </p>
          )}
          <div className="table-wrap"><table className="table-stack">
            <caption className="muted">فروش هر ۳۰ روز، اسمی و به قیمت امروز</caption>
            <thead><tr><th scope="col">۳۰ روز تا</th><th scope="col">فروش</th><th scope="col">به قیمت امروز</th><th scope="col">تغییر قیمت تا دوره بعد</th><th scope="col">کالای مقایسه‌شده</th></tr></thead>
            <tbody>{real.map((r) => (
              <tr key={r.period}><td>{faDate(r.period_end)}</td><td>{faTomanCompact(r.revenue)}</td><td>{faTomanCompact(r.real_revenue)}</td>
                <td>{r.price_change == null ? '—' : faPct(r.price_change)}</td><td>{faInt(r.matched)}</td></tr>
            ))}</tbody>
          </table></div>
          <p className="muted" style={{ margin: 0 }}>
            تغییر قیمت هر دوره میانه تغییر قیمت فهرست (پیش از تخفیف) کالاهایی است که هم در آن دوره و هم در دوره بعد فروخته شده‌اند؛
            اگر کمتر از ۳ کالا مشترک باشد، تغییری فرض نمی‌شود («—»). فقط فاکتورهای معتبر. برای اینکه تحلیل مشتری (گروه‌بندی مشتریان و ارزش عمر) هم به قیمت امروز حساب شود،
            در <Link href="/settings#infl-h">تنظیمات</Link> «حذف اثر تورم» را روشن کنید.
          </p>
        </div></div>
      </Details>

      {fb.sent === 0 && <p id="k-fb">در این بازه پرسش رضایت مشتری ارسال نشده است.</p>}
      {fb.sent > 0 && (
        <Details id="k-fb" title="نظر مشتریان پس از خرید" extra={<><span className="muted">{faInt(fb.days)} روز اخیر</span></>}>
          <div className="card"><div className="card-body" style={{ display: 'grid', gap: 12 }}>
            <p style={{ margin: 0 }}>
              {faInt(fb.answered)} پاسخ از {faInt(fb.sent)} پرسش ({fb.response_rate == null ? '—' : faPct(fb.response_rate)})
              {fb.average != null && <> · میانگین رضایت <b>{faDec(fb.average)}</b> از ۵</>}
            </p>
            <div className="chips">{[5, 4, 3, 2, 1].map((g) => <span key={g}>{faInt(g)}: {faInt(fb.distribution[String(g)] ?? 0)}</span>)}</div>
            {fb.low.length > 0 && (
              <ul className="today-list">{fb.low.map((l) => (
                <li key={`${l.customer_id}-${l.answered_at}`}><Link href={`/customers/${l.customer_id}`}>{l.customer}</Link> · {faInt(l.score)} از ۵ · {faDate(l.answered_at)}
                  {l.comment && <div className="muted">«{l.comment}»</div>}</li>
              ))}</ul>
            )}
            <p className="muted" style={{ margin: 0 }}>فقط مشتریانی که پاسخ داده‌اند شمرده می‌شوند؛ ناراضی‌ها معمولاً کمتر پاسخ می‌دهند، پس میانگین واقعی احتمالاً کمتر است.</p>
          </div></div>
        </Details>
      )}

      <Details id="k-ident" title="مشتری شناخته‌شده در فاکتورها" extra={<><span className="muted">۹۰ روز اخیر · فقط فاکتورهای معتبر</span></>}>
        <div className="card"><div className="card-body" style={{ display: 'grid', gap: 12 }}>
          {idr.recent.invoices === 0 ? <p className="muted" style={{ margin: 0 }}>در ۹۰ روز اخیر فاکتوری نیست.</p> : (
            <>
              <p style={{ margin: 0 }}>
                <b>{faPct(idr.recent.rate ?? 0)}</b> فاکتورها ({faInt(idr.recent.identified)} از {faInt(idr.recent.invoices)}) مشتری مشخص دارند.
                {idr.recent.invoices > idr.recent.identified && <> فروش {faTomanCompact(idr.recent.unidentified_sales)} بی‌نام بوده است: این خریداران در تحلیل مشتری، کمپین، باشگاه و یادآوری خرید دوباره نیستند.</>}
              </p>
              <div className="table-wrap"><table className="table-stack">
                <caption className="muted">به تفکیک دوره‌های ۳۰ روزه</caption>
                <thead><tr><th scope="col">۳۰ روز تا</th><th scope="col">فاکتور</th><th scope="col">با مشتری</th><th scope="col">درصد</th></tr></thead>
                <tbody>{idr.by_period.map((m) => (
                  <tr key={m.period_end}><td>{faDate(m.period_end)}</td><td>{faInt(m.invoices)}</td><td>{faInt(m.identified)}</td><td>{m.rate == null ? '—' : faPct(m.rate)}</td></tr>
                ))}</tbody>
              </table></div>
              <div className="table-wrap"><table className="table-stack">
                <caption className="muted">به تفکیک ثبت‌کننده (۹۰ روز)</caption>
                <thead><tr><th scope="col">ثبت‌کننده</th><th scope="col">فاکتور</th><th scope="col">با مشتری</th><th scope="col">درصد</th></tr></thead>
                <tbody>{idr.by_recorder.map((r, i) => (
                  <tr key={`${r.kind}-${r.user_id ?? i}`}>
                    <td>{RECORDER_FA[r.kind]}{r.user_id && (r.kind === 'staff' || r.kind === 'former_member') ? <> <bdi dir="ltr" className="muted">…{r.user_id.slice(-4)}</bdi></> : null}</td>
                    <td>{faInt(r.invoices)}</td><td>{faInt(r.identified)}</td><td>{r.rate == null ? '—' : faPct(r.rate)}</td></tr>
                ))}</tbody>
              </table></div>
              <p className="muted" style={{ margin: 0 }}>
                برای بالا بردن این عدد: هنگام فروش شماره همراه را بپرسید (با رضایت صریح برای پیامک)، و باشگاه مشتریان را دلیل گرفتن شماره کنید.
                ثبت‌کننده از این نسخه به بعد ثبت می‌شود؛ فاکتورهای قبلی «پیش از ثبت ثبت‌کننده» هستند.
              </p>
            </>
          )}
        </div></div>
      </Details>

      {SECTIONS.map((sec) => (
        <Details key={sec} id={`k-${sec}`} title={SECTION_META[sec].label} extra={<><b className="group-verdict">{groupLine(sec)}</b> · {SECTION_META[sec].note}</>}>
          <div className="kpi-grid">
            {Object.entries(k[sec]).sort(([, a], [, b]) => Number(b.available) - Number(a.available))
              .map(([name, v]) => <Tile key={name} sec={sec} name={name} v={v} cmp={judged[sec][name]} />)}
          </div>
        </Details>
      ))}
    </main>
  );
}
