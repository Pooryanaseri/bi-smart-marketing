import Link from 'next/link';
import { redirect } from 'next/navigation';
import { getSessionClaims } from '@/lib/auth';
import { withTenant } from '@/lib/db';
import { analyticsAsOf } from '@/lib/as-of';
import { faDate, faDec, faInt, faPct, faTomanCompact } from '@/lib/format';
import {
  customerGroups, ERASE_NOTICE, explainSegment, getCustomerOverview, searchCustomers, SEGMENT_META, SEGMENT_ORDER,
  type GroupBounds, type GroupsPreview,
} from '@/modules/customer-intelligence';
import { GroupsForm } from './groups-form';
import { eraseCustomerAction } from '../actions';

export const dynamic = 'force-dynamic';

const fmt = (n: number | null) => faDec(n);

/** Customers (moved from the dashboard): find one by name, code or phone; the groups (RFM) and who is in each, with why. */
export default async function CustomersPage({ searchParams }: { searchParams: Promise<{ segment?: string; notice?: string; q?: string; all?: string; groups?: string; pv?: string; ar?: string; ch?: string; fh?: string; nm?: string; tp?: string }> }) {
  const claims = await getSessionClaims();
  if (!claims) redirect('/');
  const asOf = analyticsAsOf();
  const sp = await searchParams;
  const { segment: segParam, notice, q: qParam, all } = sp;
  // «ببین چه می‌شود» (0167): the boundaries typed in the groups form, previewed before the owner saves them
  const int = (v?: string) => { const n = Number((v ?? '').replace(/[۰-۹]/g, (d) => String('۰۱۲۳۴۵۶۷۸۹'.indexOf(d)))); return Number.isInteger(n) ? n : NaN; };
  const asked: GroupBounds | null = sp.pv === '1'
    ? { atRisk: int(sp.ar), churned: int(sp.ch), fHigh: int(sp.fh), newMax: int(sp.nm), topPct: int(sp.tp) } : null;
  const activeSegment = SEGMENT_ORDER.find((s) => s === segParam) ?? null;
  const q = qParam?.trim().slice(0, 60) || null;
  const data = await withTenant(claims, async (db) => ({
    rfmResult: await getCustomerOverview(db, asOf, activeSegment),
    hits: q ? await searchCustomers(db, q) : null,
    // 0166: the store's own boundaries decide the groups (from its kind of store, then its own sales)
    bounds: (await db.query<{ at_risk: number; churned: number; f_high: number; new_max: number; top: number }>(`SELECT
        coalesce(a.r_at_risk_days, 90) AS at_risk, coalesce(a.r_churned_days, 180) AS churned, coalesce(a.f_high, 4) AS f_high,
        coalesce(a.new_max_orders, 2) AS new_max, round((1 - coalesce(a.m_high_percentile, 0.75)) * 100)::int AS top
      FROM (SELECT 1) one LEFT JOIN public.analytics_settings a ON true`)).rows[0],
  }));
  let preview: GroupsPreview | null = null, groupsError: string | null = null;
  if (asked) {
    if (Object.values(asked).some((v) => Number.isNaN(v))) groupsError = 'عددها را کامل و بدون اعشار بنویسید.';
    else {
      try { preview = await withTenant(claims, (db) => customerGroups(db, asked, false)); }
      catch (e) { const m = (e as Error).message ?? ''; groupsError = /[آ-ی]/.test(m) ? m : 'این مرزها پذیرفته نشد.'; }
    }
  }
  const current: GroupBounds = { atRisk: data.bounds.at_risk, churned: data.bounds.churned, fHigh: data.bounds.f_high, newMax: data.bounds.new_max, topPct: data.bounds.top };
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
          <div className="muted">{faInt(data.rfmResult.total)} مشتری خریدار · تحلیل تا {faDate(asOf)}</div>
        </div>
      </header>

      <form method="get" className="inline-form" style={{ marginBlockEnd: 16 }} role="search">
        <input name="q" defaultValue={q ?? ''} placeholder="نام، کد یا شماره همراه" aria-label="جست‌وجوی مشتری" style={{ inlineSize: 260, flex: 'none' }} />
        <button type="submit" className="btn">جست‌وجو</button>
        {q && <Link href="/customers" className="muted">پاک کردن</Link>}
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
        <div>
          <div className="section-head">
            <h2>گروه‌های مشتری</h2>
            {activeSegment && <Link href="/customers" className="muted">نمایش همه</Link>}
          </div>
          <div className="card"><div className="card-body seg-bars">
            {segs.map((s) => {
              const meta = SEGMENT_META[s.segment];
              return (
                <Link
                  key={s.segment}
                  href={`/customers?segment=${encodeURIComponent(s.segment)}`}
                  className={`seg-row${activeSegment === s.segment ? ' active' : ''}`}
                  aria-label={`${meta.label}: ${faInt(s.customers)} مشتری`}
                >
                  <span>{meta.label}</span>
                  <span className="seg-track"><span className={`seg-fill ${meta.tone}`} style={{ inlineSize: `${(s.customers / maxSeg) * 100}%`, display: 'block' }} /></span>
                  <span className="seg-count">{faInt(s.customers)} نفر</span>
                </Link>
              );
            })}
            <p className="muted" style={{ margin: 0 }}>
              {activeSegment ? SEGMENT_META[activeSegment].action : 'روی هر گروه بزنید تا مشتریانش و دلیل قرارگیری‌شان را ببینید.'}
            </p>
            <GroupsForm bounds={asked && !Object.values(asked).some((v) => Number.isNaN(v)) ? asked : current} preview={preview} owner={claims.seller_role === 'owner'}
              saved={sp.groups === 'saved'} error={groupsError} />
          </div></div>
        </div>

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
                      <th className="num">احتمال رفتن</th>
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
                        <td className="num">{faPct(c.churnProbability)}</td>
                        <td className="wrap">
                          <details className="evidence">
                            <summary>{explainSegment(c, fmt)}</summary>
                            <ul>
                              <li>میانگین فاصله خرید: {faDec(c.ipiDays)} روز{c.evidence.values.ipi_is_seller_median_fallback ? ' (میانه فروشگاه، چون یک خرید دارد)' : ''}</li>
                              <li>خرید بعدی مورد انتظار: {faDate(c.expectedNextPurchase)}</li>
                              <li>میانگین سبد: {faTomanCompact(c.aov)} · سود خالص سال: {faTomanCompact(c.netProfit)}</li>
                              <li>ارزش عمر تخمینی (با فرض ادامه رابطه): {faTomanCompact(c.clv)}</li>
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
            <p><Link href={`/customers?all=1${activeSegment ? `&segment=${encodeURIComponent(activeSegment)}` : ''}`}>نمایش {faInt(more)} مشتری دیگر</Link></p>
          )}
        </div>
      </div>
    </main>
  );
}
