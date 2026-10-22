import Link from 'next/link';
import { redirect } from 'next/navigation';
import { getSessionClaims } from '@/lib/auth';
import { withTenant } from '@/lib/db';
import { analyticsAsOf } from '@/lib/as-of';
import { faDate, faInt, faPct, faTomanCompact } from '@/lib/format';
import { CHANNEL_FA, isChannel } from '@/modules/acquisition';
import { getReturnRates, REASON_FA, REASON_HINT, REASONS, topReason, type Dimension, type RateRow } from '@/modules/returns';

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
    <div className="card"><div className="table-wrap"><table>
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
  const claims = await getSessionClaims();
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
              <Link key={d} href={`/returns?days=${d}`} className={`btn${d === days ? ' btn-primary' : ''}`} aria-current={d === days ? 'page' : undefined}>{faInt(d)} روز</Link>
            ))}
          </nav>
          <Link href="/kpi" className="btn">شاخص‌ها</Link><Link href="/" className="btn">داشبورد</Link>
        </div>
      </header>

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

          <section className="section" aria-labelledby="why-h">
            <div className="section-head"><h2 id="why-h">چرا برمی‌گردانند؟</h2>
              <span className="muted">دلیل {faInt(recorded)} مرجوعی از {faInt(store.returned)} ثبت شده</span></div>
            <div className="card"><div className="card-body">
              {reasons.length === 0 ? <p className="muted" style={{ marginBlock: 0 }}>مرجوعی‌ای نیست.</p> : (
                <ul style={{ marginBlock: 0 }}>
                  {reasons.map(([k, n]) => <li key={k}>{REASON_FA[k as keyof typeof REASON_FA] ?? k}: {faInt(n)} ({faPct(n / store.returned)})</li>)}
                </ul>
              )}
              <p className="muted">دلیل هر مرجوعی را در صفحه همان مشتری، کنار فاکتور، ثبت کنید؛ در فایل ورود فاکتور هم ستون «دلیل مرجوعی» خوانده می‌شود
                ({REASONS.map((r) => REASON_FA[r]).join('، ')}).</p>
            </div></div>
          </section>

          <section className="section" aria-labelledby="prod-h">
            <div className="section-head"><h2 id="prod-h">کالاها</h2><span className="muted">مرتب‌شده بر اساس نرخ مرجوعی</span></div>
            <Table rows={products} first="کالا" />
          </section>

          <section className="section" aria-labelledby="cat-h">
            <div className="section-head"><h2 id="cat-h">دسته‌ها، روش پرداخت، تخفیف و کانال جذب</h2></div>
            <Table rows={[...of('category')]} first="دسته" />
            <div style={{ marginBlockStart: 12 }}><Table rows={[...of('payment'), ...of('discount')]} first="روش پرداخت / تخفیف" /></div>
            <div style={{ marginBlockStart: 12 }}><Table rows={of('channel')} first="کانال جذب" /></div>
          </section>

          <section className="section" aria-labelledby="cust-h">
            <div className="section-head"><h2 id="cust-h">مشتریانی که بیش از حد برمی‌گردانند</h2>
              <span className="muted">دست‌کم ۳ سفارش و نرخ به‌طور معنادار بالاتر از فروشگاه</span></div>
            <Table rows={of('customer')} first="مشتری" link={(r) => `/customers/${r.key}`} hint={false} />
            <p className="muted">
              این مشتریان در محاسبه سود واقعی (هزینه خدمت‌رسانی) زیان‌ده‌تر دیده می‌شوند و اگر زیان‌ده باشند مشوق پولی نمی‌گیرند. پیش از هر اقدام
              دلیل مرجوعی‌هایشان را ببینید؛ مرجوعی به‌خاطر ایراد کالا تقصیر مشتری نیست.
            </p>
          </section>

          <p className="muted">
            «بالاتر از فروشگاه» یعنی حتی پایین‌ترین حد بازه ۹۵٪ نرخ مرجوعی از نرخ کل فروشگاه بیشتر است، پس اتفاقی نیست؛ زیر ۲۰ سفارش داوری نمی‌شود.
            هزینه هر مرجوعی: پیک رفت و برگشت و کارمزد درگاهی که برنمی‌گردد. مرجوعی مال کل سفارش است: نرخ یک کالا نرخ سفارش‌هایی است که آن کالا را داشته‌اند.
          </p>
        </>
      )}
    </main>
  );
}
