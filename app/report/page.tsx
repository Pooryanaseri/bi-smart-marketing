import {RealGrowth} from '../real-growth';
import { Opened } from '../service-review/opened';
import {ownerApprovals} from '@/modules/support/reviews';
import Link from 'next/link';
import { redirect } from 'next/navigation';
import { AccessInactive, Kpi, QualityNotice } from '../home-states';
import { Details, Findings } from '../finding';
import { insightCards } from '../insight-findings';
import { getOpenInsights } from '@/modules/insights';
import { getSessionClaims } from '@/lib/auth';
import { withTenant } from '@/lib/db';
import { analyticsAsOf } from '@/lib/as-of';
import { faDate, faDateTime, faDec, faInt, faPct, faTomanCompact } from '@/lib/format';
import {
  explainInventory, getInventoryIntelligence, SIGNAL_META, summarizeInventory, TREND_LABEL,
  type InventoryRow, type InventorySignal,
} from '@/modules/inventory';
import { getCustomerOverview, type Segment } from '@/modules/customer-intelligence';
import { explainRule, getBasketRules } from '@/modules/recommender';
import { getCampaigns, getCampaignSettings } from '@/modules/action-engine';
import { CampaignsSection } from '../campaigns-section';
import { describeAudit, getAuditTrail, ROLE_LABEL } from '@/modules/audit';
import { getDataQuality } from '@/modules/ingestion';
import { getBenchmark, getSalesSummary } from '@/modules/profitability';
import { SalesSection } from '../sales-section';
import { PlainSummary } from '../plain-summary';
import { explainSales } from '@/lib/explain.mjs';
import { getJourney, getOpenSuggestions, getOutcomeSummary, getSuggestionSummary } from '@/modules/suggestions';
import { SuggestionsSection } from '../suggestions-section';
import { FilterLink } from '../filter-link';

export const dynamic = 'force-dynamic';

const SIGNAL_RANK: Record<InventorySignal, number> = { restock: 0, dead_stock: 1, low_velocity: 2, healthy: 3 };
const fmt = (n: number | null) => faDec(n);
// the most urgent first (restock, dead stock, slow): a large store's every product (500 rows, most of the page's
// weight on a phone) is one tap away
const INV_FIRST = 40;

/** The store report (/report): everything the dashboard showed — sales, suggestions, campaigns, stock, basket, audit.
 *  The daily page is the home («امروز»); customers have their own page (/customers). */
export default async function ReportPage({ searchParams }: { searchParams: Promise<{ journey?:string; notice?: string; inv?: string }> }) {
  const claims = await getSessionClaims('/report');
  if (!claims) redirect('/');

  const asOf = analyticsAsOf();
  const { journey:fromJourney, notice, inv: invParam } = await searchParams;

  // the two slowest reads (the benchmark, the second-purchase journey) on their own connection, at the same time as the rest
  const slow = withTenant(claims, async (db) => ({ benchmark: await getBenchmark(db, asOf), journey: await getJourney(db, asOf) }));
  slow.catch(() => undefined);                                    // awaited below (its error shown like any other)
  const approvals=claims.seller_role==='owner'?await withTenant(claims,ownerApprovals):{direct:false,campaigns:[],suggestions:[]};
  const directApproval=approvals.direct;
  const main = withTenant(claims, async (db) => {
    const seller = await db.query<{ name: string }>('SELECT name FROM public.sellers LIMIT 1');
    return {
      sellerName: seller.rows[0]?.name ?? '—',
      inventoryResult: await getInventoryIntelligence(db, asOf),
      rfmResult: await getCustomerOverview(db, asOf, null, false),
      basket: await getBasketRules(db, asOf),
      campaigns: await getCampaigns(db),
      ...await getCampaignSettings(db),
      // RLS returns audit rows to owners only; staff get an empty trail.
      audit: claims.seller_role === 'owner' ? await getAuditTrail(db) : null,
      quality: await getDataQuality(db),
      sales: await getSalesSummary(db, asOf, 30),
      suggestions: await getOpenSuggestions(db),
      suggestionSummary: await getSuggestionSummary(db),
      suggestionOutcomes: await getOutcomeSummary(db),
      insights: await getOpenInsights(db),
    };
  });
  const data = { ...(await main), ...(await slow) };

  // A valid token without an active membership (revoked user / suspended seller)
  // sees no seller row at all: say so instead of rendering an empty dashboard.
  if (data.sellerName === '—') return <AccessInactive />;
  const inventory = data.inventoryResult.rows;
  const source = data.rfmResult.source;
  const stale = source.kind === 'snapshot' && source.asOf < asOf;

  const inv = summarizeInventory(inventory);
  const month = explainSales(data.sales.current, data.sales.previous, { period: `${faInt(data.sales.days)} روز`, vs: `${faInt(data.sales.days)} روز قبل از آن` });
  const segs = data.rfmResult.segments;
  const segCount = (s: Segment) => segs.find((x) => x.segment === s)?.customers ?? 0;
  const atRiskValue = segs.find((x) => x.segment === 'At Risk')?.monetary ?? 0;
  const inventoryRows = [...inventory].sort(
    (a, b) => SIGNAL_RANK[a.signal] - SIGNAL_RANK[b.signal] || a.sku.localeCompare(b.sku)
  );

  return (
    <main className="shell">{fromJourney==='1'&&<Opened path="new"/>}
      <header className="topbar">
        <div>
          <h1>گزارش فروشگاه {data.sellerName}</h1>
          <div className="muted">تحلیل تا {faDate(asOf)} · فقط فاکتورهای معتبر</div>
          <div className={stale ? 'badge warning' : 'muted'} style={{ marginBlockStart: 4, whiteSpace:"normal", overflowWrap:"anywhere", maxWidth:"100%" }}>
            {source.kind === 'snapshot'
              ? `آخرین به‌روزرسانی ${faDateTime(source.computedAt)} · داده‌ها تا ${faDate(source.asOf)}`
              : 'با اطلاعات فعلی فروشگاه'}
          </div>
        </div>
        <div className="topbar-actions"><Link href="/inquiries" className="btn">ثبت استعلام</Link></div>
      </header>
      <RealGrowth claims={claims} mode="detail" />

      <QualityNotice q={data.quality} />

      <h2>خلاصه مدیریتی</h2>
      <PlainSummary title={`${faInt(data.sales.days)} روز اخیر به زبان ساده`} {...month} />
      <section className="kpis" aria-label="عددهای مهم">
        <Kpi tone="danger" label="نیاز فوری به تأمین" value={faInt(inv.restock)} note="پوشش موجودی کمتر از مرز و تقاضای غیرنزولی" />
        <Kpi tone="warning" label="کالای راکد" value={faInt(inv.deadStock)} note={`${faInt(inv.deadStockUnits)} واحد، ${inv.deadStockValue === null ? 'ارزش نامشخص' : `به ارزش ${faTomanCompact(inv.deadStockValue)}`}`} />
        <Kpi tone="primary" label="مشتریان ویژه" value={faInt(segCount('VIP'))} note={`از ${faInt(data.rfmResult.total)} مشتری خریدار`} />
        <Kpi tone="info" label="در حال رفتن" value={faInt(segCount('At Risk'))} note={`خرید سالانه ${faTomanCompact(atRiskValue)}`} />
      </section>

      <Findings id="find-h" title="مهم‌ترین یافته‌ها" empty="یافته تحلیلی تازه‌ای نداریم. وضعیت پیشنهادها و کمپین‌ها را در صف بررسی ببینید.">
        {insightCards(data.insights.filter((i) => i.automation !== 'info').slice(0, 3), ['pricing', 'dead_stock', 'product_pnl', 'scoreboard', 'buy_plan', 'credit'], claims.seller_role === 'owner', '/report')}
      </Findings>
      {data.insights.filter((i) => i.automation !== 'info').length > 3 && <p className="muted"><Link href={claims.seller_role==='owner'?'/decisions#evidence-panel':'/insights'}>همه یافته‌ها</Link></p>}


      <SalesSection s={data.sales} bench={data.benchmark} />

      {claims.seller_role==='owner'&&!directApproval&&<Link href="/decisions" className="btn">صف بررسی مربی · پس از بررسی، تصمیم نهایی هر مورد در همین گزارش فعال می‌شود</Link>}
      <SuggestionsSection ready={approvals.suggestions} items={data.suggestions} summary={data.suggestionSummary} outcomes={data.suggestionOutcomes} journey={data.journey} canDecide={directApproval} />

      <CampaignsSection ready={approvals.campaigns} canDispatch={claims.seller_role==='owner'} campaigns={data.campaigns} messagingEnabled={data.messagingEnabled} smsCost={data.smsCost} withLink={data.withLink} canDecide={directApproval} notice={notice} />

      <Details id="sec-1" title="هوش موجودی" extra={<><span className="muted">سرعت فروش در {faInt(inventoryRows[0]?.windowDays ?? 30)} روز اخیر · مرتب‌شده بر اساس فوریت · <Link href="/pricing">تخفیف پله‌ای کالاهای راکد</Link> · <Link href="/replenishment">یادآوری خرید دوباره</Link></span></>}>
        <div className="card">
          {inventoryRows.length === 0 ? (
            <div className="empty">هنوز کالایی ثبت نشده است.</div>
          ) : (
            <div className="table-wrap">
              <table className="table-stack">
                <thead>
                  <tr>
                    <th>کالا</th>
                    <th>وضعیت</th>
                    <th className="num">موجودی</th>
                    <th className="num">سرعت (روزانه)</th>
                    <th className="num">روز پوشش</th>
                    <th>روند</th>
                    <th className="num">روز بدون فروش</th>
                    <th>شواهد و اقدام</th>
                  </tr>
                </thead>
                <tbody>
                  {(invParam === 'all' ? inventoryRows : inventoryRows.slice(0, INV_FIRST)).map((r) => <InventoryTr key={r.productId} r={r} />)}
                </tbody>
              </table>
              {invParam !== 'all' && inventoryRows.length > INV_FIRST && (
                <p className="muted" style={{ margin: 12 }}>
                  {faInt(INV_FIRST)} کالای فوری‌تر نشان داده شد. <FilterLink href="/report?inv=all#sec-1">نمایش همه {faInt(inventoryRows.length)} کالا</FilterLink>
                </p>
              )}
            </div>
          )}
        </div>
      </Details>

      <Details id="sec-2" title="فروش مکمل (سبد خرید)" extra={<><span className="muted">فقط قواعد با نمونه کافی و بالابری بالاتر از یک، مرتب‌شده بر اساس امتیاز سود، اطمینان و موجودی</span></>}>
        <div className="card">
          {data.basket.length === 0 ? (
            <div className="empty">هنوز الگوی خرید معناداری با نمونه کافی پیدا نشده است.</div>
          ) : (
            <div className="table-wrap">
              <table className="table-stack">
                <thead>
                  <tr>
                    <th>خریدار این کالا…</th>
                    <th>…این را هم پیشنهاد دهید</th>
                    <th className="num">اطمینان</th>
                    <th className="num">بالابری</th>
                    <th className="num">نمونه</th>
                    <th className="num">سود هر واحد</th>
                    <th className="num">امتیاز</th>
                    <th>شواهد</th>
                  </tr>
                </thead>
                <tbody>
                  {data.basket.slice(0, 8).map((r) => (
                    <tr key={`${r.antecedentId}:${r.consequentId}`}>
                      <td><div>{r.antecedentName}</div><div className="muted">{r.antecedentSku}</div></td>
                      <td>
                        <div>{r.consequentName}</div>
                        <div className="muted">{r.consequentSku}{r.consequentInStock ? '' : ' · ناموجود'}</div>
                      </td>
                      <td className="num">{faPct(r.confidence)}</td>
                      <td className="num">{faDec(r.lift)} برابر</td>
                      <td className="num">{faInt(r.pairCount)}</td>
                      <td className="num">{faTomanCompact(r.consequentUnitProfit)}</td>
                      <td className="num">{faDec(r.score)}</td>
                      <td className="wrap">
                        <details className="evidence">
                          <summary>چرا این پیشنهاد؟</summary>
                          <ul>{explainRule(r, faInt, faDec).map((l) => <li key={l}>{l}</li>)}</ul>
                        </details>
                      </td>
                    </tr>
                  ))}
                </tbody>
              </table>
            </div>
          )}
        </div>
      </Details>

      <section className="section" aria-labelledby="cust-link-h">
        <div className="card"><div className="card-body">
          <h2 id="cust-link-h" className="details-title" style={{ margin: 0 }}>مشتریان و گروه‌ها</h2>
          <p className="muted" style={{ margin: '4px 0 8px' }}>{faInt(data.rfmResult.total)} مشتری خریدار · مشتریان ویژه {faInt(segCount('VIP'))} · در حال رفتن {faInt(segCount('At Risk'))}</p>
          <Link href="/customers" className="btn">دیدن مشتریان</Link>
        </div></div>
      </section>
      {data.audit && (
        <Details id="sec-3" title="رویدادهای اخیر (ثبت ممیزی)" extra={<><span className={`badge ${data.audit.chain.ok ? 'success' : 'danger'}`}>
              {data.audit.chain.ok
                ? `زنجیره ممیزی سالم است (${faInt(data.audit.chain.rows)} رویداد)`
                : `هشدار: رویداد شماره ${faInt(data.audit.chain.firstBrokenSeq)} دست‌کاری شده است`}
            </span></>}>
          <div className="card">
            {data.audit.entries.length === 0 ? (
              <div className="empty">هنوز رویدادی ثبت نشده است.</div>
            ) : (
              <div className="table-wrap">
                <table className="table-stack">
                  <thead><tr><th className="num">#</th><th>زمان</th><th>انجام‌دهنده</th><th>رویداد</th></tr></thead>
                  <tbody>
                    {data.audit.entries.map((e) => (
                      <tr key={e.seq}>
                        <td className="num">{faInt(e.seq)}</td>
                        <td>{faDateTime(e.createdAt)}</td>
                        <td>{ROLE_LABEL[e.actorRole] ?? e.actorRole}</td>
                        <td className="wrap">{describeAudit(e)}</td>
                      </tr>
                    ))}
                  </tbody>
                </table>
              </div>
            )}
          </div>
          <p className="muted">این فهرست فقط‌افزودنی است؛ هیچ‌کس، حتی مدیر پایگاه داده، نمی‌تواند رویدادی را بی‌ردپا تغییر دهد.</p>
        </Details>
      )}
    </main>
  );
}

function InventoryTr({ r }: { r: InventoryRow }) {
  const meta = SIGNAL_META[r.signal];
  return (
    <tr>
      <td>
        <div>{r.name}</div>
        <div className="muted">{r.sku}</div>
      </td>
      <td><span className={`badge ${meta.tone}`}>{meta.label}</span></td>
      <td className="num">{faInt(r.onHand)}</td>
      <td className="num">{faDec(r.velocity)}</td>
      <td className="num">{r.daysOfCover === null ? '—' : faInt(r.daysOfCover)}</td>
      <td>{TREND_LABEL[r.trend]}</td>
      <td className="num">{faInt(r.daysNoSale)}</td>
      <td className="wrap">
        <details className="evidence">
          <summary>{meta.action}</summary>
          <ul>{explainInventory(r, fmt).map((l) => <li key={l}>{l}</li>)}</ul>
        </details>
      </td>
    </tr>
  );
}
