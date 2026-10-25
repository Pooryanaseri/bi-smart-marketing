import Link from 'next/link';
import { getSessionClaims } from '@/lib/auth';
import { withTenant } from '@/lib/db';
import { analyticsAsOf } from '@/lib/as-of';
import { faDate, faInt, faTomanCompact } from '@/lib/format';
import { getDataQuality } from '@/modules/ingestion';
import { getSalesSummary } from '@/modules/profitability';
import { getInbox } from '@/modules/today';
import { AccessInactive, QualityNotice, SignedOut } from './home-states';
import { Inbox } from './inbox';
import { Delta } from './sales-section';
import { greeting, PlainSummary } from './plain-summary';
import { explainSales } from '@/lib/explain.mjs';

export const dynamic = 'force-dynamic';

/**
 * Home («امروز»): what the owner needs every day, on one page — this week's sales and net profit, then every decision
 * and alert. Everything the dashboard showed is in the store report (/report); customers in /customers.
 */
export default async function HomePage() {
  const claims = await getSessionClaims();
  if (!claims) return <SignedOut />;
  const asOf = analyticsAsOf();
  const owner = claims.seller_role === 'owner';
  const data = await withTenant(claims, async (db) => ({
    sellerName: (await db.query<{ name: string }>('SELECT name FROM public.sellers LIMIT 1')).rows[0]?.name ?? '—',
    week: await getSalesSummary(db, asOf, 7),
    items: await getInbox(db, asOf),
    quality: await getDataQuality(db),
  }));
  // a valid token without an active membership (revoked user / suspended seller) sees no seller row at all
  if (data.sellerName === '—') return <AccessInactive />;
  const c = data.week.current, p = data.week.previous;
  const waiting = data.items.filter((i) => i.decidable).length;
  const week = explainSales(c, p, { period: 'هفته', vs: 'هفته قبل' });

  return (
    <main className="shell">
      <header className="topbar">
        <div>
          <h1>امروز</h1>
          <div className="muted">{greeting()}، {data.sellerName} · {faDate(asOf)}</div>
        </div>
        <div className="topbar-actions">
          <Link href="/sell" className="btn btn-primary wide-only">ثبت فروش</Link>
          <Link href="/report" className="btn">گزارش فروشگاه</Link>
        </div>
      </header>

      <QualityNotice q={data.quality} />

      <section className="kpis home-kpis" aria-label="این هفته">
        <div className="kpi primary">
          <div className="kpi-label">فروش ۷ روز اخیر</div>
          <div className="kpi-value">{faTomanCompact(c.revenue)}</div>
          <Delta cur={c.revenue} prev={p.revenue} vs="هفته قبل" />
        </div>
        <div className="kpi success">
          <div className="kpi-label">سود خالص ۷ روز اخیر</div>
          <div className="kpi-value">{faTomanCompact(c.net_profit)}</div>
          <Delta cur={c.net_profit} prev={p.net_profit} vs="هفته قبل" />
        </div>
        <div className={`kpi ${waiting ? 'warning' : 'info'}`}>
          <div className="kpi-label">منتظر تصمیم شما</div>
          <div className="kpi-value">{faInt(waiting)}</div>
          <div className="kpi-note">{waiting ? 'پایین همین صفحه' : 'کاری منتظر نیست'}</div>
        </div>
      </section>

      <PlainSummary title="این هفته به زبان ساده" tone={week.tone} headline={week.headline} reasons={week.reasons} next={week.next} link={week.link} />

      <Inbox items={data.items} owner={owner} />
    </main>
  );
}
