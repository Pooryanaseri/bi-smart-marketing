import Link from 'next/link';
import { getSessionClaims } from '@/lib/auth';
import { withTenant } from '@/lib/db';
import { analyticsAsOf } from '@/lib/as-of';
import { faDate, faDateTime, faDec, faInt, faPct, faTomanCompact } from '@/lib/format';
import { DEV_ACCOUNTS } from '@/lib/dev-accounts';
import { authConfigFromEnv } from '@/lib/gotrue.mjs';
import {
  explainInventory, getInventoryIntelligence, SIGNAL_META, summarizeInventory, TREND_LABEL,
  type InventoryRow, type InventorySignal,
} from '@/modules/inventory';
import {
  ERASE_NOTICE, explainSegment, getCustomerOverview, SEGMENT_META, SEGMENT_ORDER, type Segment,
} from '@/modules/customer-intelligence';
import { explainRule, getBasketRules } from '@/modules/recommender';
import { getCampaigns, getMessagingEnabled, getSmsCost } from '@/modules/action-engine';
import { CampaignsSection } from './campaigns-section';
import { eraseCustomerAction } from './actions';
import { describeAudit, getAuditTrail, ROLE_LABEL } from '@/modules/audit';
import { getDataQuality, type DataQuality } from '@/modules/ingestion';
import { getBenchmark, getSalesSummary } from '@/modules/profitability';
import { SalesSection } from './sales-section';
import { getJourney, getOpenSuggestions, getOutcomeSummary, getSuggestionSummary } from '@/modules/suggestions';
import { SuggestionsSection } from './suggestions-section';

export const dynamic = 'force-dynamic';

const SIGNAL_RANK: Record<InventorySignal, number> = { restock: 0, dead_stock: 1, low_velocity: 2, healthy: 3 };
const fmt = (n: number | null) => faDec(n);

function devLoginEnabled() {
  return process.env.NODE_ENV !== 'production' && process.env.DEV_LOGIN_ENABLED === 'true';
}

function SignedOut() {
  return (
    <main className="shell">
      <div className="card login">
        <div className="card-body">
          <h1 style={{ marginBlockStart: 0, fontSize: 20 }}>ورود به داشبورد</h1>
          <p className="muted">
            فروشگاه و نقش شما فقط از عضویت ثبت‌شده در سرور تعیین می‌شود، نه از انتخاب مرورگر. در محیط توسعه یکی از کاربران نمونه را انتخاب کنید.
          </p>
          {devLoginEnabled() ? (
            <form action="/api/dev-login" method="post">
              {Object.entries(DEV_ACCOUNTS).map(([key, a]) => (
                <button key={key} className="btn btn-primary" name="account" value={key} type="submit">
                  ورود به‌عنوان {a.label}
                </button>
              ))}
            </form>
          ) : authConfigFromEnv() ? null : (
            <p className="notice">ورود آزمایشی غیرفعال است. برای توسعه محلی DEV_LOGIN_ENABLED=true را تنظیم کنید.</p>
          )}
          {authConfigFromEnv() && <Link href="/login" className="btn btn-primary">ورود با ایمیل</Link>}
        </div>
      </div>
    </main>
  );
}

export default async function DashboardPage({ searchParams }: { searchParams: Promise<{ segment?: string; notice?: string }> }) {
  const claims = await getSessionClaims();
  if (!claims) return <SignedOut />;

  const asOf = analyticsAsOf();
  const { segment: segParam, notice } = await searchParams;
  const activeSegment = SEGMENT_ORDER.find((s) => s === segParam) ?? null;

  const data = await withTenant(claims, async (db) => {
    const seller = await db.query<{ name: string }>('SELECT name FROM public.sellers LIMIT 1');
    return {
      sellerName: seller.rows[0]?.name ?? '—',
      inventoryResult: await getInventoryIntelligence(db, asOf),
      rfmResult: await getCustomerOverview(db, asOf, activeSegment),
      basket: await getBasketRules(db, asOf),
      campaigns: await getCampaigns(db),
      messagingEnabled: await getMessagingEnabled(db),
      smsCost: await getSmsCost(db),
      // RLS returns audit rows to owners only; staff get an empty trail.
      audit: claims.seller_role === 'owner' ? await getAuditTrail(db) : null,
      quality: await getDataQuality(db),
      sales: await getSalesSummary(db, asOf, 30),
      benchmark: await getBenchmark(db, asOf),
      suggestions: await getOpenSuggestions(db),
      suggestionSummary: await getSuggestionSummary(db),
      suggestionOutcomes: await getOutcomeSummary(db),
      journey: await getJourney(db, asOf),
    };
  });

  // A valid token without an active membership (revoked user / suspended seller)
  // sees no seller row at all: say so instead of rendering an empty dashboard.
  if (data.sellerName === '—') return <AccessInactive />;
  const inventory = data.inventoryResult.rows;
  const source = data.rfmResult.source;
  const stale = source.kind === 'snapshot' && source.asOf < asOf;

  const inv = summarizeInventory(inventory);
  const segs = data.rfmResult.segments;
  const maxSeg = Math.max(1, ...segs.map((s) => s.customers));
  const segCount = (s: Segment) => segs.find((x) => x.segment === s)?.customers ?? 0;
  const atRiskValue = segs.find((x) => x.segment === 'At Risk')?.monetary ?? 0;
  const inventoryRows = [...inventory].sort(
    (a, b) => SIGNAL_RANK[a.signal] - SIGNAL_RANK[b.signal] || a.sku.localeCompare(b.sku)
  );
  const customers = data.rfmResult.top;

  return (
    <main className="shell">
      <header className="topbar">
        <div className="brand">
          <div className="brand-mark" aria-hidden>ه</div>
          <div>
            <h1>{data.sellerName}</h1>
            <div className="muted">هوش تجاری · تحلیل تا {faDate(asOf)} · فقط فاکتورهای معتبر</div>
            <div className={stale ? 'badge warning' : 'muted'} style={{ marginBlockStart: 4 }}>
              {source.kind === 'snapshot'
                ? `${stale ? 'هشدار: ' : ''}داده‌های تحلیلی از عکس شبانه ${faDate(source.asOf)}، محاسبه‌شده در ${faDateTime(source.computedAt)}`
                : 'محاسبه زنده (هنوز عکس شبانه‌ای ساخته نشده است)'}
            </div>
          </div>
        </div>
        <div className="topbar-actions">
          <Link href="/today" className="btn btn-primary">امروز چه کنم؟</Link>
          <Link href="/inquiries" className="btn">ثبت استعلام</Link>
          <Link href="/kpi" className="btn">شاخص‌ها (KPI)</Link>
          <Link href="/returns" className="btn">مرجوعی‌ها</Link>
          <Link href="/carts" className="btn">سبدهای نیمه‌کاره</Link>
          <Link href="/forecast" className="btn">پیش‌بینی فروش</Link>
          <Link href="/basket" className="btn">سبد و باندل</Link>
          <Link href="/uplift" className="btn">اثر کمپین‌ها</Link>
          <Link href="/competitors" className="btn">قیمت رقبا</Link>
          <Link href="/models" className="btn">مدل‌ها</Link>
          <Link href="/accounting" className="btn">حسابداری</Link>
          <Link href="/calendar" className="btn">تقویم</Link>
          <Link href="/settings" className="btn">تنظیمات</Link>
          <Link href="/import" className="btn">ورود داده</Link>
          {claims.seller_role === 'owner' && <Link href="/status" className="btn">وضعیت سامانه</Link>}
          <form action="/api/logout" method="post">
            <button className="btn" type="submit">خروج</button>
          </form>
        </div>
      </header>

      <QualityNotice q={data.quality} />

      <section className="kpis" aria-label="شاخص‌های کلیدی">
        <Kpi tone="danger" label="نیاز فوری به تأمین" value={faInt(inv.restock)} note="پوشش موجودی کمتر از آستانه و تقاضای غیرنزولی" />
        <Kpi tone="warning" label="کالای راکد" value={faInt(inv.deadStock)} note={`${faInt(inv.deadStockUnits)} واحد، ${inv.deadStockValue === null ? 'ارزش نامشخص' : `به ارزش ${faTomanCompact(inv.deadStockValue)}`}`} />
        <Kpi tone="primary" label="مشتریان ویژه" value={faInt(segCount('VIP'))} note={`از ${faInt(data.rfmResult.total)} مشتری خریدار`} />
        <Kpi tone="info" label="در معرض ریزش" value={faInt(segCount('At Risk'))} note={`خرید سالانه ${faTomanCompact(atRiskValue)}`} />
      </section>

      <SalesSection s={data.sales} bench={data.benchmark} />

      <SuggestionsSection items={data.suggestions} summary={data.suggestionSummary} outcomes={data.suggestionOutcomes} journey={data.journey} canDecide={claims.seller_role === 'owner'} />

      <CampaignsSection campaigns={data.campaigns} messagingEnabled={data.messagingEnabled} smsCost={data.smsCost} canDecide={claims.seller_role === 'owner'} notice={notice} />

      <section className="section">
        <div className="section-head">
          <h2>هوش موجودی</h2>
          <span className="muted">سرعت فروش در {faInt(inventoryRows[0]?.windowDays ?? 30)} روز اخیر · مرتب‌شده بر اساس فوریت · <Link href="/pricing">تخفیف پله‌ای کالاهای راکد</Link> · <Link href="/replenishment">یادآوری خرید دوباره</Link></span>
        </div>
        <div className="card">
          {inventoryRows.length === 0 ? (
            <div className="empty">هنوز کالایی ثبت نشده است.</div>
          ) : (
            <div className="table-wrap">
              <table>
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
                  {inventoryRows.map((r) => <InventoryTr key={r.productId} r={r} />)}
                </tbody>
              </table>
            </div>
          )}
        </div>
      </section>

      <section className="section">
        <div className="section-head">
          <h2>فروش مکمل (سبد خرید)</h2>
          <span className="muted">فقط قواعد با نمونه کافی و بالابری بالاتر از یک، مرتب‌شده بر اساس امتیاز سود، اطمینان و موجودی</span>
        </div>
        <div className="card">
          {data.basket.length === 0 ? (
            <div className="empty">هنوز الگوی خرید معناداری با نمونه کافی پیدا نشده است.</div>
          ) : (
            <div className="table-wrap">
              <table>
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
      </section>

      <section className="section grid-2">
        <div>
          <div className="section-head">
            <h2>سگمنت‌های RFM</h2>
            {activeSegment && <Link href="/" className="muted">نمایش همه</Link>}
          </div>
          <div className="card"><div className="card-body seg-bars">
            {segs.map((s) => {
              const meta = SEGMENT_META[s.segment];
              return (
                <Link
                  key={s.segment}
                  href={`/?segment=${encodeURIComponent(s.segment)}`}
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
              {activeSegment ? SEGMENT_META[activeSegment].action : 'روی هر سگمنت بزنید تا مشتریان و دلیل قرارگیری‌شان را ببینید.'}
            </p>
          </div></div>
        </div>

        <div>
          <div className="section-head">
            <h2>{activeSegment ? SEGMENT_META[activeSegment].label : 'مشتریان با بیشترین خرید'}</h2>
            <span className="muted">{faInt(customers.length)} مورد</span>
          </div>
          {notice && ERASE_NOTICE[notice] && (
            <p className="notice" role="status" style={{ marginBlockEnd: 12 }}>{ERASE_NOTICE[notice]}</p>
          )}
          <div className="card">
            {customers.length === 0 ? (
              <div className="empty">مشتری‌ای در این سگمنت نیست.</div>
            ) : (
              <div className="table-wrap">
                <table>
                  <thead>
                    <tr>
                      <th>مشتری</th>
                      <th>سگمنت</th>
                      <th className="num">آخرین خرید</th>
                      <th className="num">دفعات (سال)</th>
                      <th className="num">مبلغ (سال)</th>
                      <th className="num">احتمال ریزش</th>
                      <th>چرا؟</th>
                    </tr>
                  </thead>
                  <tbody>
                    {customers.map((c) => (
                      <tr key={c.customerId}>
                        <td>
                          <div><Link href={`/customers/${c.customerId}`}>{c.erased ? 'مشتری ناشناس‌شده' : (c.fullName ?? c.code)}</Link></div>
                          <div className="muted">{c.code}{c.erased ? ' · داده شخصی حذف شده' : c.contactable ? '' : ' · بدون رضایت پیام'}</div>
                        </td>
                        <td>
                          <span className={`badge ${SEGMENT_META[c.segment].tone}`}>{SEGMENT_META[c.segment].label}</span>
                          {Number.isFinite(c.rScore) && <div className="muted" dir="ltr" style={{ fontSize: 12 }}>R{faInt(c.rScore)} F{faInt(c.fScore)} M{faInt(c.mScore)}</div>}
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
                              <li>CLV تخمینی (با فرض ادامه رابطه): {faTomanCompact(c.clv)}</li>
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
        </div>
      </section>
      {data.audit && (
        <section className="section">
          <div className="section-head">
            <h2>رویدادهای اخیر (ثبت ممیزی)</h2>
            <span className={`badge ${data.audit.chain.ok ? 'success' : 'danger'}`}>
              {data.audit.chain.ok
                ? `زنجیره ممیزی سالم است (${faInt(data.audit.chain.rows)} رویداد)`
                : `هشدار: رویداد شماره ${faInt(data.audit.chain.firstBrokenSeq)} دست‌کاری شده است`}
            </span>
          </div>
          <div className="card">
            {data.audit.entries.length === 0 ? (
              <div className="empty">هنوز رویدادی ثبت نشده است.</div>
            ) : (
              <div className="table-wrap">
                <table>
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
        </section>
      )}
    </main>
  );
}

function AccessInactive() {
  return (
    <main className="shell">
      <div className="card login">
        <div className="card-body">
          <h1 style={{ marginBlockStart: 0, fontSize: 20 }}>دسترسی شما فعال نیست</h1>
          <p className="muted">
            عضویت شما در این فروشگاه لغو شده یا فروشگاه موقتاً غیرفعال است. اگر فکر می‌کنید اشتباهی رخ داده، با مالک فروشگاه تماس بگیرید.
          </p>
          <form action="/api/logout" method="post">
            <button className="btn" type="submit">خروج</button>
          </form>
        </div>
      </div>
    </main>
  );
}

/** PDF §4: analytics on incomplete or inconsistent data are shown only with a warning. */
function QualityNotice({ q }: { q: DataQuality }) {
  const items = [
    q.products_without_cost > 0 && `${faInt(q.products_without_cost)} کالای فعال بدون بهای تمام‌شده (سود آن‌ها بیش از واقع نشان داده می‌شود)`,
    q.products_negative_margin > 0 && `${faInt(q.products_negative_margin)} کالا با قیمت فروش کمتر از بها`,
    q.invoices_total_mismatch > 0 && `${faInt(q.invoices_total_mismatch)} فاکتور که جمع کلش با اجزا نمی‌خواند`,
    q.invoices_without_items > 0 && `${faInt(q.invoices_without_items)} فاکتور بدون ردیف کالا`,
    q.open_import_errors > 0 && `${faInt(q.open_import_errors)} ردیف ردشده در ورودهای ۳۰ روز اخیر`,
  ].filter(Boolean) as string[];
  if (items.length === 0) return null;
  return (
    <div className="notice warn-notice" role="status" style={{ marginBlockEnd: 16 }}>
      <strong>کیفیت داده:</strong> تحلیل‌ها با این داده‌ها محاسبه شده‌اند؛ پیش از تصمیم بررسی کنید.
      <ul style={{ margin: '6px 0 0', paddingInlineStart: 18 }}>{items.map((t) => <li key={t}>{t}</li>)}</ul>
      <Link href="/import">مشاهده ورودها و خطاها</Link>
    </div>
  );
}

function Kpi({ tone, label, value, note }: { tone: string; label: string; value: string; note: string }) {
  return (
    <div className={`kpi ${tone}`}>
      <div className="kpi-label">{label}</div>
      <div className="kpi-value">{value}</div>
      <div className="kpi-note">{note}</div>
    </div>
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
