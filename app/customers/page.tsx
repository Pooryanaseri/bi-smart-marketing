import {Identities} from './identity';
import {pairs} from '@/modules/customer-intelligence/identity';
import {RealGrowth} from '../real-growth';
import Link from 'next/link';
import { redirect } from 'next/navigation';
import { getSessionClaims } from '@/lib/auth';
import {model,acquisitionFirst} from '@/modules/acquisition/adaptive';
import {Adaptive} from '../acquisition/adaptive';
import { withTenant } from '@/lib/db';
import { analyticsAsOf } from '@/lib/as-of';
import { faDate, faDec, faInt, faPct, faRiskScore, faTomanCompact } from '@/lib/format';
import {
  ERASE_NOTICE, explainSegment, getCustomerOverview, searchCustomers, SEGMENT_META, SEGMENT_ORDER,
} from '@/modules/customer-intelligence';
import { eraseCustomerAction, winbackAction } from '../actions';
import { FilterLink } from '../filter-link';

export const dynamic = 'force-dynamic';

const fmt = (n: number | null) => faDec(n);

/** Customers (moved from the dashboard): find one by name, code or phone; the groups (RFM) and who is in each, with why. */
export default async function CustomersPage({ searchParams }: { searchParams: Promise<{ identity?:string;pairs?:string;segment?: string; notice?: string; q?: string; all?: string}> }) {
  const claims = await getSessionClaims('/customers');
  if (!claims) redirect('/');
  const asOf = analyticsAsOf();
  const { identity,pairs:pairPage,segment: segParam, notice, q: qParam, all } = await searchParams;
  const page=Math.max(1,Math.min(1000000,Math.floor(Number(pairPage)||1)));
  const activeSegment = SEGMENT_ORDER.find((s) => s === segParam) ?? null;
  const q = qParam?.trim().slice(0, 60) || null;
  const data = await withTenant(claims, async (db) => ({
    pairs:claims.seller_role==="owner"?await pairs(db,page):[],
    adaptive:claims.seller_role==="owner"?await model(db,asOf):null,rfmResult: await getCustomerOverview(db, asOf, activeSegment),
    hits: q ? await searchCustomers(db, q) : null,
    // 0166: the store's own boundaries decide the groups (from its kind of store, then its own sales)
    bounds: (await db.query<{ at_risk: number; churned: number; f_high: number; new_max: number; top: number }>(`SELECT
        coalesce(a.r_at_risk_days, 90) AS at_risk, coalesce(a.r_churned_days, 180) AS churned, coalesce(a.f_high, 4) AS f_high,
        coalesce(a.new_max_orders, 2) AS new_max, round((1 - coalesce(a.m_high_percentile, 0.75)) * 100)::int AS top
      FROM (SELECT 1) one LEFT JOIN public.analytics_settings a ON true`)).rows[0],
  }));
  const segs = data.rfmResult.segments;
  const maxSeg = Math.max(1, ...segs.map((s) => s.customers));
  // ten at first: a phone shows each as a card; the rest one tap away
  const customers = all === '1' ? data.rfmResult.top : data.rfmResult.top.slice(0, 10);
  const more = data.rfmResult.top.length - customers.length;

  return (
    <main className="shell">
      <header className="topbar">
        <div>
          <h1>مشتریان</h1>
          <div className="muted">{faInt(data.rfmResult.total)} مشتری خریدار · تاریخ مبنای تحلیل {faDate(data.rfmResult.source.kind === 'snapshot' ? data.rfmResult.source.asOf : asOf)}</div>
        </div>
      </header>
      {claims.seller_role==="owner"&&<Identities rows={data.pairs} notice={identity} page={page}/>}
      <RealGrowth claims={claims} mode="customers" />

      {data.adaptive&&<Adaptive m={data.adaptive}/>}
      <nav className="topbar-actions" aria-label="کارهای مشتریان">
        <Link className="btn" href={data.adaptive&&acquisitionFirst(data.adaptive)?"/acquisition/hub#leads":"/#follow-up"}>پیگیری امروز</Link>
        {claims.seller_role === 'owner' && activeSegment === 'At Risk' && !q && customers.length > 0 && (
          <>{data.adaptive&&acquisitionFirst(data.adaptive)&&<small>برای این فروشگاه فاصله خرید به‌تنهایی دلیل رفتن مشتری نیست. پیش از کمپین، نیاز مشتری را بررسی کن.</small>}{(!data.adaptive||!acquisitionFirst(data.adaptive))&&<form action={winbackAction}><button type="submit" className="btn btn-primary">آماده‌سازی کمپین بازگشت برای مشتریانی که مدتی خرید نکرده‌اند</button></form>}</>
        )}
        <Link className="btn" href="/report#campaigns-h">مدیریت کمپین‌ها</Link>
      </nav>
      <form method="get" className="inline-form" style={{ marginBlockEnd: 16 }} role="search">
        <input name="q" defaultValue={q ?? ''} placeholder="نام، کد یا شماره همراه" aria-label="جست‌وجوی مشتری" className="customer-query" />
        <button type="submit" className="btn">جست‌وجو</button>
        {q && <FilterLink href="/customers" className="muted">پاک کردن</FilterLink>}
      </form>
      {data.hits && (
        <section className="section" aria-labelledby="hits-h">
          <div className="section-head"><h2 id="hits-h">نتیجه جست‌وجو</h2><span className="muted">{faInt(data.hits.length)} مورد</span></div>
          {data.hits.length === 0 ? <p className="notice">مشتری‌ای با «{q}» پیدا نشد.</p> : (
            <ul className="hit-list card">
              {data.hits.map((h) => (
                <li key={h.id}>
                  <Link href={`/customers/${h.id}`}><strong>{h.erased ? 'مشتری ناشناس‌شده' : (h.name ?? h.code)}</strong></Link>
                  <span className="muted"> · {h.erased ? 'داده شخصی حذف شده' : h.code}{h.segment ? ` · ${SEGMENT_META[h.segment].label}` : ''}{h.lastPurchase ? ` · آخرین خرید ${faDate(h.lastPurchase)}` : ' · بدون خرید'}</span>
                </li>
              ))}
            </ul>
          )}
        </section>
      )}

        <div className="grid-2">
        <details className="card card-body" open={!!activeSegment}><summary>گروه‌های مشتری</summary>
          <div className="section-head">
            {activeSegment && <FilterLink href="/customers" className="muted">نمایش همه</FilterLink>}
          </div>
          <div className="card"><div className="card-body seg-bars">
            {segs.map((s) => {
              const meta = SEGMENT_META[s.segment];
              return (
                <FilterLink
                  key={s.segment}
                  href={`/customers?segment=${encodeURIComponent(s.segment)}`}
                  className={`seg-row${activeSegment === s.segment ? ' active' : ''}`}
                  aria-label={`${meta.label}: ${faInt(s.customers)} مشتری`}
                >
                  <span>{meta.label}</span>
                  <span className="seg-track"><span className={`seg-fill ${meta.tone}`} style={{ inlineSize: `${(s.customers / maxSeg) * 100}%`, display: 'block' }} /></span>
                  <span className="seg-count">{faInt(s.customers)} نفر</span>
                </FilterLink>
              );
            })}
            <p className="muted" style={{ margin: 0 }}>
              {activeSegment ? SEGMENT_META[activeSegment].action : 'روی هر گروه بزنید تا مشتریانش و دلیل قرارگیری‌شان را ببینید.'}
            </p>
            <p className="muted" style={{ margin: 0 }} data-no-clamp>
              مرزهای پایه در نبود الگوی معتبر شخصی، کالایی یا گروه مشابه · «در حال رفتن» بعد از {faInt(data.bounds.at_risk)} روز بی‌خریدی، «رفته» بعد از {faInt(data.bounds.churned)} روز؛
              «مشتری ویژه» از {faInt(data.bounds.f_high)} خرید و جزو {faInt(data.bounds.top)}٪ بالای خرید؛ «تازه‌وارد» تا {faInt(data.bounds.new_max)} خرید.
              {' '}{claims.seller_role!=='staff' && <Link href="/customers/groups">تنظیم گروه‌ها با خودتان</Link>}
            </p>
          </div></div>
        </details>

        <div>
          <div className="section-head">
            <h2>{activeSegment ? SEGMENT_META[activeSegment].label : 'مشتریان با بیشترین خرید'}</h2>
            <span className="muted">{faInt(data.rfmResult.top.length)} مورد</span>
          </div>
          {notice && ERASE_NOTICE[notice] && (
            <p className="notice" role="status" style={{ marginBlockEnd: 12 }}>{ERASE_NOTICE[notice]}</p>
          )}
          <div className="card">
            {customers.length === 0 ? (
              <div className="empty">مشتری‌ای در این گروه نیست.</div>
            ) : (
              <div className="table-wrap">
                <table className="table-stack">
                  <thead>
                    <tr>
                      <th>مشتری</th>
                      <th>گروه</th>
                      <th className="num">آخرین خرید</th>
                      <th className="num">دفعات (سال)</th>
                      <th className="num">مبلغ (سال)</th>
                      <th className="num">امتیاز خطر از دست دادن مشتری</th>
                      <th>چرا؟</th>
                    </tr>
                  </thead>
                  <tbody>
                    {customers.map((c) => (
                      <tr key={c.customerId}>
                        <td>
                          <div><Link href={`/customers/${c.customerId}`}>{c.erased ? 'مشتری ناشناس‌شده' : (c.fullName ?? c.code)}</Link></div>
                          <div className="muted">{c.erased ? 'داده شخصی حذف شده' : `${c.code}${c.contactable ? '' : ' · بدون رضایت پیام'}`}</div>
                        </td>
                        <td>
                          <span className={`badge ${SEGMENT_META[c.segment].tone}`}>{SEGMENT_META[c.segment].label}</span>
                        </td>
                        <td className="num">{faInt(c.recencyDays)} روز پیش</td>
                        <td className="num">{faInt(c.frequency)}</td>
                        <td className="num">{faTomanCompact(c.monetary)}</td>
                        <td className="num">{faRiskScore(c.churnProbability)}</td>
                        <td className="wrap">
                          <details className="evidence">
                            <summary>{explainSegment(c, fmt)}</summary>
                            <ul>
                              <li>فاصله برآوردی خرید {faDec(c.ipiDays)} روز · {({personal:'الگوی خود مشتری',product:'چرخه کالا',peers:'خریداران گروه مشابه',store:'الگوی فروشگاه'} as Record<string,string>)[String(c.evidence.values.cycle_basis)]??'فروشگاه'}</li>
                              <li>مرز بررسی تأخیر {faInt(c.evidence.thresholds.r_at_risk_days)} روز · مرز رفتن مشتری {faInt(c.evidence.thresholds.r_churned_days)} روز</li>
                              <li>خرید بعدی مورد انتظار: {faDate(c.expectedNextPurchase)}</li>
                              <li>میانگین سبد: {faTomanCompact(c.aov)}{claims.seller_role!=='staff' && <> · سود حاصل از فروش سال {faTomanCompact(c.netProfit)}</>}</li>
                              {claims.seller_role!=='staff' && <li>ارزش عمر تخمینی (با فرض ادامه رابطه) {faTomanCompact(c.clv)}</li>}
                              <li>نرخ مرجوعی: {faPct(c.returnRate)} · سهم خرید تخفیف‌دار: {faPct(c.discountRatio)}</li>
                              <li>اقدام پیشنهادی: {SEGMENT_META[c.segment].action}</li>
                            </ul>
                            {claims.seller_role === 'owner' && !c.erased && (
                              <form action={eraseCustomerAction} className="erase-form">
                                <input type="hidden" name="customerId" value={c.customerId} />
                                <label htmlFor={`erase-${c.customerId}`}>حذف داده‌های شخصی (برگشت‌ناپذیر)</label>
                                <input id={`erase-${c.customerId}`} name="reason" className="input" required minLength={5} maxLength={200} placeholder="دلیل، مثلاً: درخواست کتبی مشتری" />
                                <button className="btn btn-danger" type="submit">حذف و ناشناس‌سازی</button>
                                <p className="muted">نام، تلفن، ایمیل، تاریخ تولد و شهر پاک می‌شود؛ فاکتورها و آمار بدون نام می‌مانند.</p>
                              </form>
                            )}
                          </details>
                        </td>
                      </tr>
                    ))}
                  </tbody>
                </table>
              </div>
            )}
          </div>
          {more > 0 && (
            <p><FilterLink href={`/customers?all=1${activeSegment ? `&segment=${encodeURIComponent(activeSegment)}` : ''}`}>نمایش {faInt(more)} مشتری دیگر</FilterLink></p>
          )}
        </div>
      </div>
    </main>
  );
}
