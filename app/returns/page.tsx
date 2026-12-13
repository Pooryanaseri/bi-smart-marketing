import Link from 'next/link';
import { Details, Finding, Findings } from '../finding';
import { redirect } from 'next/navigation';
import { getSessionClaims } from '@/lib/auth';
import { withTenant } from '@/lib/db';
import { analyticsAsOf } from '@/lib/as-of';
import { faDate, faInt, faPct, faTomanCompact } from '@/lib/format';
import { CHANNEL_FA, isChannel } from '@/modules/acquisition';
import { getReturnRates, REASON_FA, REASON_HINT, REASONS, topReason, type Dimension, type RateRow } from '@/modules/returns';
import { FilterLink } from '../filter-link';

export const dynamic = 'force-dynamic';

const DAYS = [90, 180, 365];
const VERDICT: Record<RateRow['verdict'], { text: string; tone: string }> = {
  high: { text: 'بالاتر از فروشگاه', tone: 'danger' },
  low: { text: 'پایین‌تر از فروشگاه', tone: 'success' },
  normal: { text: 'مثل فروشگاه', tone: 'neutral' },
  insufficient: { text: 'سفارش کم', tone: 'neutral' },
  store: { text: '', tone: '' },
};
const PAY_FA: Record<string, string> = { online: 'پرداخت آنلاین', cod: 'پرداخت در محل', unknown: 'نامعلوم' };
const DISC_FA: Record<string, string> = { discounted: 'با تخفیف', full_price: 'بدون تخفیف' };

function labelOf(r: RateRow): string {
  if (r.dimension === 'payment') return PAY_FA[r.key] ?? r.key;
  if (r.dimension === 'discount') return DISC_FA[r.key] ?? r.key;
  if (r.dimension === 'channel') return isChannel(r.key) ? CHANNEL_FA[r.key] : CHANNEL_FA.unknown;
  if (r.dimension === 'category' && r.key === 'none') return 'بدون دسته';
  return r.label ?? r.key;
}

/** hint: the store-side advice for a high group's top reason (products, categories ...; not for a customer) */
function Table({ rows, first, link, hint = true }: { rows: RateRow[]; first: string; link?: (r: RateRow) => string; hint?: boolean }) {
  return (
    <div className="card"><div className="table-wrap"><table className="table-stack">
      <thead><tr><th>{first}</th><th className="num">سفارش</th><th className="num">مرجوعی</th><th className="num">نرخ (بازه ۹۵٪)</th>
        <th>نتیجه</th><th className="num">هزینه مرجوعی‌ها</th><th>دلیل اصلی</th></tr></thead>
      <tbody>
        {rows.length === 0 && <tr><td colSpan={7} className="muted">موردی نیست.</td></tr>}
        {rows.map((r) => {
          const v = VERDICT[r.verdict];
          const top = topReason(r.reasons);
          return (
            <tr key={r.key}>
              <td className="wrap">{link ? <Link href={link(r)}>{labelOf(r)}</Link> : labelOf(r)}</td>
              <td className="num">{faInt(r.orders)}</td>
              <td className="num">{faInt(r.returned)}</td>
              <td className="num">{faPct(r.rate)}<div className="muted" style={{ fontSize: 12 }}>{faPct(r.lo)} تا {faPct(r.hi)}</div></td>
              <td>{v.tone && <span className={`badge ${v.tone}`}>{v.text}</span>}</td>
              <td className="num">{faTomanCompact(r.return_cost)}</td>
              <td className="wrap">{top ? <>{REASON_FA[top]}{hint && r.verdict === 'high' && REASON_HINT[top] && <div className="muted" style={{ fontSize: 12 }}>{REASON_HINT[top]}</div>}</> : '—'}</td>
            </tr>
          );
        })}
      </tbody>
    </table></div></div>
  );
}

/** Where returns come from, what they cost and why (migration 0085). */
export default async function ReturnsPage({ searchParams }: { searchParams: Promise<{ days?: string }> }) {
  const claims = await getSessionClaims('/returns');
  if (!claims) redirect('/');
  const sp = await searchParams;
  const days = DAYS.includes(Number(sp.days)) ? Number(sp.days) : 365;
  const asOf = analyticsAsOf();
  const rows = await withTenant(claims, (db) => getReturnRates(db, asOf, days));
  const of = (d: Dimension) => rows.filter((r) => r.dimension === d);
  const store = of('overall')[0];
  const products = of('product');
  const flagged = products.filter((r) => r.verdict === 'high');
  const reasons = store ? Object.entries(store.reasons).sort((a, b) => b[1] - a[1]) : [];
  const recorded = reasons.filter(([k]) => k !== 'unrecorded').reduce((a, [, n]) => a + n, 0);
  // "high" only when the group's 95% range is above the store's rate (0085): not a few unlucky orders
  const highs = [...flagged.sort((a, b) => b.return_cost - a.return_cost).slice(0, 3),
    ...rows.filter((r) => ['payment', 'discount', 'channel', 'category'].includes(r.dimension) && r.verdict === 'high').slice(0, 2)];

  return (
    <main className="shell">
      <header className="topbar">
        <div>
          <h1>تحلیل مرجوعی</h1>
          <div className="muted">سفارش‌های معتبر {faInt(days)} روز تا {faDate(asOf)} · فاکتورهای لغوشده، تقلبی و نامعتبر حساب نمی‌شوند</div>
        </div>
        <div className="topbar-actions">
          <nav className="seg-control" aria-label="بازه">
            {DAYS.map((d) => (
              <FilterLink key={d} href={`/returns?days=${d}`} className={`btn${d === days ? ' btn-primary' : ''}`} aria-current={d === days ? 'page' : undefined}>{faInt(d)} روز</FilterLink>
            ))}
          </nav>
          <Link href="/kpi" className="btn">عددهای مهم</Link>
        </div>
      </header>

      {store && (
        <Findings id="find-h" empty="هیچ کالا یا گروهی به‌طور معنادار بیشتر از معمول فروشگاه مرجوع نمی‌شود.">
          {highs.map((r) => {
            const top = topReason(r.reasons);
            return (
              <Finding key={`${r.dimension}-${r.key}`} tone="bad" title={`${labelOf(r)}: بیشتر از معمول مرجوع می‌شود`}
                data={`${faInt(r.returned)} مرجوعی از ${faInt(r.orders)} سفارش (${faPct(r.rate)}؛ کل فروشگاه ${faPct(store.rate)})`}
                analysis={`این فاصله تصادفی نیست${top ? `؛ دلیل اصلی: ${REASON_FA[top]}` : '؛ دلیل مرجوعی‌ها ثبت نشده'}.`}
                action={(top && REASON_HINT[top]) || 'دلیل مرجوعی‌ها را هنگام ثبت بپرسید تا علت معلوم شود'}
                value={`هزینه این مرجوعی‌ها ${faTomanCompact(r.return_cost)}`} />
            );
          })}
        </Findings>
      )}

      {!store ? (
        <div className="card"><div className="empty">در این بازه سفارشی ثبت نشده است.</div></div>
      ) : (
        <>
          <section className="section" aria-labelledby="sum-h">
            <div className="section-head"><h2 id="sum-h">خلاصه</h2></div>
            <div className="card"><div className="card-body">
              <p style={{ marginBlock: 0 }}>
                {faInt(store.returned)} مرجوعی از {faInt(store.orders)} سفارش ({faPct(store.rate)})؛ هزینه این مرجوعی‌ها {faTomanCompact(store.return_cost)}.
                {' '}{flagged.length > 0 ? `${faInt(flagged.length)} کالا بیش از حد معمول فروشگاه مرجوع می‌شود.` : 'هیچ کالایی به‌طور معنادار بیشتر از فروشگاه مرجوع نمی‌شود.'}
              </p>
              {store.return_cost === 0 && store.returned > 0 && (
                <p className="muted">هزینه پیک رفت‌وبرگشت و کارمزد درگاه هنوز وارد نشده است (<Link href="/settings#cost-h">تنظیم هزینه‌ها</Link>)؛ تا آن موقع هزینه صفر نشان داده می‌شود.</p>
              )}
            </div></div>
          </section>

          <Details id="why-h" title="چرا برمی‌گردانند؟" extra={<><span className="muted">دلیل {faInt(recorded)} مرجوعی از {faInt(store.returned)} ثبت شده</span></>}>
            <div className="card"><div className="card-body">
              {reasons.length === 0 ? <p className="muted" style={{ marginBlock: 0 }}>مرجوعی‌ای نیست.</p> : (
                <ul style={{ marginBlock: 0 }}>
                  {reasons.map(([k, n]) => <li key={k}>{REASON_FA[k as keyof typeof REASON_FA] ?? k}: {faInt(n)} ({faPct(n / store.returned)})</li>)}
                </ul>
              )}
              <p className="muted">دلیل هر مرجوعی را در صفحه همان مشتری، کنار فاکتور، ثبت کنید؛ در فایل ورود فاکتور هم ستون «دلیل مرجوعی» خوانده می‌شود
                ({REASONS.map((r) => REASON_FA[r]).join('، ')}).</p>
            </div></div>
          </Details>

          <Details id="prod-h" title="کالاها" extra={<><span className="muted">مرتب‌شده بر اساس نرخ مرجوعی</span></>}>
            <Table rows={products} first="کالا" />
          </Details>

          <Details id="cat-h" title="دسته‌ها، روش پرداخت، تخفیف و کانال جذب">
            <Table rows={[...of('category')]} first="دسته" />
            <div style={{ marginBlockStart: 12 }}><Table rows={[...of('payment'), ...of('discount')]} first="روش پرداخت / تخفیف" /></div>
            <div style={{ marginBlockStart: 12 }}><Table rows={of('channel')} first="کانال جذب" /></div>
          </Details>

          <Details id="cust-h" title="مشتریانی که بیش از حد برمی‌گردانند" extra={<><span className="muted">دست‌کم ۳ سفارش و نرخ به‌طور معنادار بالاتر از فروشگاه</span></>}>
            <Table rows={of('customer')} first="مشتری" link={(r) => `/customers/${r.key}`} hint={false} />
            <p className="muted">
              این مشتریان در محاسبه سود واقعی (هزینه خدمت‌رسانی) زیان‌ده‌تر دیده می‌شوند و اگر زیان‌ده باشند مشوق پولی نمی‌گیرند. پیش از هر اقدام
              دلیل مرجوعی‌هایشان را ببینید؛ مرجوعی به‌خاطر ایراد کالا تقصیر مشتری نیست.
            </p>
          </Details>

          <p className="muted">
            «بالاتر از فروشگاه» یعنی حتی پایین‌ترین حد بازه ۹۵٪ نرخ مرجوعی از نرخ کل فروشگاه بیشتر است، پس اتفاقی نیست؛ زیر ۲۰ سفارش داوری نمی‌شود.
            هزینه هر مرجوعی: پیک رفت و برگشت و کارمزد درگاهی که برنمی‌گردد. مرجوعی مال کل سفارش است: نرخ یک کالا نرخ سفارش‌هایی است که آن کالا را داشته‌اند.
          </p>
        </>
      )}
    </main>
  );
}
