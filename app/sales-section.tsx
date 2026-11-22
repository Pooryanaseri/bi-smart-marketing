import { faDate, faDec, faInt, faPct, faTomanCompact } from '@/lib/format';
import { Details } from './finding';
import { change, GROUPING_LABEL, type Benchmark, type SalesSummary } from '@/modules/profitability';
import { SalesChart } from './sales-chart';


/** Change vs the previous period: relative %, or percentage points for a value that is itself a ratio. */
export function Delta({ cur, prev, invert = false, points = false, vs = 'دوره قبل' }: { cur: number | null; prev: number | null; invert?: boolean; points?: boolean; vs?: string }) {
  if (points) {
    if (cur === null || prev === null) return <span className="delta muted">بدون مبنای مقایسه</span>;
    const pp = (Number(cur) - Number(prev)) * 100;
    const cls = Math.abs(pp) < 0.05 ? '' : (invert ? pp < 0 : pp > 0) ? 'up' : 'down';
    return <span className={`delta ${cls}`}>{pp > 0 ? '▲' : pp < 0 ? '▼' : '■'} {faDec(Math.abs(Math.round(pp * 10) / 10))} واحد درصد نسبت به {vs}</span>;
  }
  const d = change(cur, prev);
  if (d === null) return <span className="delta muted">بدون مبنای مقایسه</span>;
  const good = invert ? d < 0 : d > 0;
  return (
    <span className={`delta ${d === 0 ? '' : good ? 'up' : 'down'}`}>
      {d > 0 ? '▲' : d < 0 ? '▼' : '■'} {faPct(Math.abs(d))} <span className="delta-vs">نسبت به {vs}</span>
    </span>
  );
}

function Stat({ label, value, children }: { label: string; value: string; children?: React.ReactNode }) {
  return (
    <div className="kpi">
      <div className="kpi-label">{label}</div>
      <div className="kpi-value">{value}</div>
      {children}
    </div>
  );
}

/** Sales and net profit (PDF §18 KPIs, phase 1): current period vs the previous one. */
export function SalesSection({ s, bench }: { s: SalesSummary; bench: Benchmark }) {
  const c = s.current, p = s.previous;
  return (
    <Details id="sales-h" title={<>فروش و سود حاصل از فروش در {faInt(s.days)} روز منتهی به {faDate(s.as_of)}</>} extra={<><span className="muted">فقط فاکتورهای معتبر</span></>}>
      <div className="sales-stats">
        <Stat label="درآمد" value={faTomanCompact(c.revenue)}><Delta cur={c.revenue} prev={p.revenue} /></Stat>
        <Stat label="سود حاصل از فروش" value={faTomanCompact(c.net_profit)}><Delta cur={c.net_profit} prev={p.net_profit} /></Stat>
        <Stat label="حاشیه سود فروش" value={faPct(c.margin)}><Delta cur={c.margin} prev={p.margin} points /></Stat>
        <Stat label="سفارش" value={faInt(c.orders)}><Delta cur={c.orders} prev={p.orders} /></Stat>
        <Stat label="میانگین سبد" value={faTomanCompact(c.aov)}><Delta cur={c.aov} prev={p.aov} /></Stat>
        <Stat label="سهم خریداران قدیمی دوره" value={faPct(c.returning_share)}>
          <span className="delta muted">{faInt(c.returning_customers)} بازگشتی · {faInt(c.new_customers)} جدید</span>
        </Stat>
        <Stat label="سهم خریداران با خرید مجدد" value={faPct(s.repeat_purchase_rate)}>
          <span className="delta muted">از {faInt(s.buyers_lifetime)} خریدار تا پایان دوره</span>
        </Stat>
        <Stat label="نرخ مرجوعی فاکتورها" value={faPct(c.return_rate)}><Delta cur={c.return_rate} prev={p.return_rate} invert /></Stat>
      </div>
      <div className="two-col" style={{ marginBlockStart: 16 }}>
        <div className="card"><div className="card-body"><SalesChart points={s.daily} /></div></div>
        <div className="card"><div className="card-body">
          <h3 style={{ marginBlockStart: 0, fontSize: 15 }}>سودآورترین دسته‌ها</h3>
          {(s.top_categories ?? []).length === 0 ? <div className="empty">داده‌ای نیست.</div> : (
            <div className="table-wrap"><table className="table-stack">
              <thead><tr><th>دسته</th><th className="num">سود ردیف‌های کالا</th><th className="num">درآمد</th></tr></thead>
              <tbody>{(s.top_categories ?? []).map((t) => (
                <tr key={t.category}><td>{t.category}</td><td className="num">{faTomanCompact(t.net_profit)}</td><td className="num">{faTomanCompact(t.revenue)}</td></tr>
              ))}</tbody>
            </table></div>
          )}
          {/* migration 0105: always there; a group shows only with 5+ stores (privacy), the store's own figures always */}
          <h3 style={{ fontSize: 15 }}>مقایسه با هم‌صنف‌ها</h3>
          <BenchmarkCard b={bench} />
        </div></div>
      </div>
      <details className="evidence" style={{ marginBlockStart: 8 }}>
        <summary>تعریف عددهای مهم</summary>
        <ul>
          <li>سود حاصل از فروش: جمع سود ردیف‌ها (تعداد × قیمت − تخفیف − تعداد × بها) منهای تخفیف فاکتور و اعتبار کیف پول مصرف‌شده؛ هزینه پیام کمپین جداگانه در هر کمپین آمده است.</li>
          <li>سهم خریداران قدیمی دوره برابر است با تعداد خریداران این دوره که پیش از شروع آن هم خرید داشته‌اند، تقسیم بر کل خریداران همین دوره.</li>
          <li>سهم خریداران با خرید مجدد: تعداد خریداران با دست‌کم دو خرید معتبر، تقسیم بر کل خریداران از ابتدا تا پایان دوره. اگر هر دو خرید اول مشتری در همین دوره باشد، او در این شاخص شمرده می‌شود و برای همین دوره مشتری جدید است.</li>
          <li>نرخ مرجوعی فاکتورها: فاکتورهای مرجوعی ÷ (تکمیل‌شده + مرجوعی) در دوره.</li>
          <li>روزها به وقت تهران؛ فاکتورهای لغو، تقلبی و نامعتبر کنار گذاشته می‌شوند.</li>
        </ul>
      </details>
    </Details>
  );
}

function BenchmarkCard({ b }: { b: Benchmark }) {
  const pct = (v: number | null) => (v == null ? '—' : faPct(v));
  return (
    <>
      <div className="table-wrap"><table className="table-stack">
        <thead><tr><th>گروه</th><th className="num">فروش روزانه</th><th className="num">میانگین سبد</th><th className="num">خرید دوباره</th><th className="num">سهم تخفیف</th></tr></thead>
        <tbody>
          <tr><td><strong>فروشگاه شما</strong></td><td className="num">{faTomanCompact(b.mine.daily_sales)}</td><td className="num">{faTomanCompact(b.mine.average_order_value)}</td>
            <td className="num">{pct(b.mine.repeat_rate)}</td><td className="num">{pct(b.mine.discount_share)}</td></tr>
          {b.groups.map((g) => (
            <tr key={g.grouping}>
              <td>{GROUPING_LABEL[g.grouping]} ({faInt(g.sellers)} فروشگاه)</td>
              <td className="num">{faTomanCompact(g.average_daily_sales)}</td>
              <td className="num">{faTomanCompact(g.average_order_value)}</td>
              <td className="num">{pct(g.repeat_rate)}</td><td className="num">{pct(g.discount_share)}</td>
            </tr>
          ))}
        </tbody>
      </table></div>
      <p className="muted" style={{ marginBlockEnd: 0 }}>
        {b.reason === 'industry_not_set' ? 'نوع کسب‌وکار مشخص نشده؛ از تنظیمات آن را مشخص کنید تا با هم‌صنف‌ها مقایسه شوید. '
          : b.reason === 'not_enough_sellers' ? `هنوز کمتر از ${faInt(b.min_sellers)} فروشگاه هم‌صنف روی پلتفرم است؛ مقایسه هم‌صنف از ${faInt(b.min_sellers)} فروشگاه نشان داده می‌شود تا عدد هیچ فروشگاهی قابل‌شناسایی نباشد. `
          : ''}
        {b.groups.some((g) => g.grouping === 'all') && 'ردیف «همه فروشگاه‌ها» صنف‌های مختلف را با هم دارد و فقط برای حدود کلی است. '}
        هر گروه میانگین فروشگاه‌هاست، نه عدد یک فروشگاه.
      </p>
    </>
  );
}
