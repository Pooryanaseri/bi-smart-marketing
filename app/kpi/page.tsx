import Link from 'next/link';
import { redirect } from 'next/navigation';
import { getSessionClaims } from '@/lib/auth';
import { withTenant } from '@/lib/db';
import { analyticsAsOf } from '@/lib/as-of';
import { faDate, faDec, faInt, faPct, faTomanCompact } from '@/lib/format';
import { getKpiSummary, KPI_DEF_FA, KPI_LABEL, type KpiSection, type KpiValue, reasonFa, SECTION_META } from '@/modules/kpi';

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

function Tile({ sec, name, v }: { sec: KpiSection; name: string; v: KpiValue }) {
  return (
    <div className={`kpi kpi-tile${v.available ? '' : ' unavailable'}`}>
      <div className="kpi-label">{KPI_LABEL[`${sec}.${name}`] ?? KPI_LABEL[name] ?? name}</div>
      <div className="kpi-value">{show(v, name)}</div>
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
  const claims = await getSessionClaims();
  if (!claims) redirect('/');
  const { days: d } = await searchParams;
  const days = PERIODS.includes(Number(d)) ? Number(d) : 30;
  const asOf = analyticsAsOf();
  const k = await withTenant(claims, (db) => getKpiSummary(db, asOf, days));
  const hero = k.profit.net_profit;

  return (
    <main className="shell">
      <header className="topbar">
        <div>
          <h1>شاخص‌های کلیدی (KPI)</h1>
          <div className="muted">
            {faInt(days)} روز تا {faDate(asOf)} · فقط فاکتورهای معتبر؛ سود پس از تخفیف و کیف پول · فعالیت سیستم: {faInt(days)} روز اخیر
          </div>
        </div>
        <div className="topbar-actions">
          <nav className="seg-control" aria-label="بازه">
            {PERIODS.map((p) => (
              <Link key={p} href={`/kpi?days=${p}`} className={`btn${p === days ? ' btn-primary' : ''}`} aria-current={p === days ? 'page' : undefined}>
                {faInt(p)} روز
              </Link>
            ))}
          </nav>
          <Link href="/acquisition" className="btn">جذب مشتری</Link>
          <Link href="/" className="btn">داشبورد</Link>
        </div>
      </header>

      <section className="section kpi-hero" aria-label="سود خالص دوره">
        <div className="kpi-label">سود خالص {faInt(days)} روز</div>
        <div className="hero-figure">{show(hero)}</div>
        <div className="kpi-note">
          حاشیه ناخالص {show(k.profit.gross_margin)} · سود به‌ازای مشتری {show(k.profit.profit_per_customer)} · درآمد {show(k.sales.revenue)}
        </div>
      </section>

      {SECTIONS.map((sec) => (
        <section key={sec} className="section" aria-labelledby={`k-${sec}`}>
          <div className="section-head"><h2 id={`k-${sec}`}>{SECTION_META[sec].label}</h2><span className="muted">{SECTION_META[sec].note}</span></div>
          <div className="kpi-grid">
            {Object.entries(k[sec]).sort(([, a], [, b]) => Number(b.available) - Number(a.available))
              .map(([name, v]) => <Tile key={name} sec={sec} name={name} v={v} />)}
          </div>
        </section>
      ))}
      <p className="muted">هر عدد از تابع <bdi dir="ltr">kpi_summary</bdi> می‌آید و تعریف و شواهدش کنارش است. شاخصی که داده‌اش هنوز نیست با دلیل خالی می‌ماند، نه عدد ساختگی.</p>
    </main>
  );
}
