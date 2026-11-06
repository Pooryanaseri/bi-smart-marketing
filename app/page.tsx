import Link from 'next/link';
import { getSessionClaims } from '@/lib/auth';
import { withTenant } from '@/lib/db';
import { analyticsAsOf } from '@/lib/as-of';
import { faDate, faInt, faTomanCompact } from '@/lib/format';
import { getDataQuality } from '@/modules/ingestion';
import { getSalesSummary } from '@/modules/profitability';
import { getInbox } from '@/modules/today';
import { getMoneyOnTable } from '@/modules/money';
import { MoneyCard } from './money-card';
import { InstallApp } from './install-app';
import { TodayPath } from './today-path';
import { CallsCard } from './calls-card';
import { getCalls } from '@/modules/calls';
import { getDailyTarget } from '@/modules/target';
import { TargetCard } from './target-card';
import { GoalCard } from './goal-card';
import { getGoalPlan } from '@/modules/goals';
import { getDayPlan } from '@/modules/dayplan';
import { DayPlanCard } from './day-plan-card';
import { getLeaks } from '@/modules/leaks';
import { getTourist } from '@/modules/tourist';
import { TouristCard } from './tourist-card';
import { ValueCard } from './value-card';
import { getGuarantee, getValueReport } from '@/modules/billing';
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
const DONE: Record<string, string> = {
  dayplan: 'برنامه امروز تأیید شد. پیام‌ها در ساعت مجاز فرستاده می‌شوند؛ پیام‌های شخصی و پیشنهاد سر صندوق با خود شماست.',
  winback_ready: 'پیام بازگشت آماده شد و پایین همین صفحه منتظر تأیید شماست. تا تأیید نکنید چیزی فرستاده نمی‌شود.',
  winback_waiting: 'پیام بازگشت قبلاً آماده شده و پایین همین صفحه منتظر تأیید شماست.',
};

export default async function HomePage({ searchParams }: { searchParams: Promise<{ done?: string; goal?: string; demo?: string; why?: string }> }) {
  const claims = await getSessionClaims();
  if (!claims) { const sp = await searchParams; return <SignedOut demo={sp.demo} why={sp.why} />; }
  const asOf = analyticsAsOf();
  const owner = claims.seller_role === 'owner';
  const { done, goal } = await searchParams;
  const data = await withTenant(claims, async (db) => {
    const d = {
    sellerName: (await db.query<{ name: string }>('SELECT name FROM public.sellers LIMIT 1')).rows[0]?.name ?? '—',
    week: await getSalesSummary(db, asOf, 7),
    items: await getInbox(db, asOf),
    quality: await getDataQuality(db),
    money: await getMoneyOnTable(db, asOf, owner),
    calls: await getCalls(db, asOf),
    target: await getDailyTarget(db, asOf),
    goals: await getGoalPlan(db, asOf),
    value: owner ? { v: await getValueReport(db), g: await getGuarantee(db) } : null,
    };
    return { ...d, plan: await getDayPlan(db, asOf, d.goals[0], d.calls.list.length), leaks: owner ? await getLeaks(db, asOf) : null, tourist: await getTourist(db, asOf, { seasonOnly: true }) };
  });
  // a valid token without an active membership (revoked user / suspended seller) sees no seller row at all
  if (data.sellerName === '—') return <AccessInactive />;
  const c = data.week.current, p = data.week.previous;
  const waiting = data.items.filter((i) => i.decidable).length;
  const week = explainSales(c, p, { period: 'هفته', vs: 'هفته قبل' });

  return (
    <main className="shell">
      <header className="topbar home-hero">
        <div>
          <div className="home-hero-greet">{greeting()}، {data.sellerName} 👋</div>
          <h1>امروز</h1>
          <div className="home-hero-date">{faDate(asOf)}</div>
        </div>
        <div className="topbar-actions">
          <Link href="/sell" className="btn btn-primary wide-only">ثبت فروش</Link>
          <Link href="/report" className="btn">گزارش فروشگاه</Link>
        </div>
      </header>

      <InstallApp />
      {done && DONE[done] && <p className="notice" role="status">{DONE[done]}</p>}
      <QualityNotice q={data.quality} />

      <TodayPath owner={owner} todayRevenue={Number(data.target.today_revenue)} planItems={data.plan.items.length}
        planApproved={data.plan.approved != null} calls={data.calls.list.length} waiting={waiting} />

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

      {/* the goal with today's floor in it, then what to do today, then where money waits */}
      <GoalCard plan={data.goals} owner={owner} callsToday={data.calls.list.length} flash={goal} planItems={data.plan.items.length}
        target={<TargetCard t={data.target} owner={owner} embedded />} />

      <DayPlanCard p={data.plan} owner={owner} />

      <CallsCard list={data.calls.list} results={data.calls.results} store={data.sellerName} />

      <MoneyCard m={data.money} leaks={data.leaks} />

      <TouristCard inSeason={data.tourist.inSeason} favorites={data.tourist.favorites} />

      {data.value && <ValueCard v={data.value.v} g={data.value.g} />}

      <PlainSummary title="این هفته به زبان ساده" tone={week.tone} headline={week.headline} reasons={week.reasons} next={week.next} link={week.link}>
        <p className="muted" style={{ margin: 0 }}><Link href="/goal#ww-h">سود این هفته در برابر یک هفته معمول، و سهم تعداد فاکتور، سبد و حاشیه سود</Link></p>
      </PlainSummary>

      <Inbox items={data.items} owner={owner} />
    </main>
  );
}
