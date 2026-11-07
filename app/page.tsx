import Link from 'next/link';
import { Suspense } from 'react';
import type { TenantClaims } from '@/lib/auth';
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
import { CallsCard } from './calls-card';
import { getCalls } from '@/modules/calls';
import { getOwnTemplate } from '@/modules/messages';
import { getDailyTarget } from '@/modules/target';
import { GoalCockpit } from './goal-cockpit';
import { getActionEffects, getActiveGoal, getGoalHistory } from '@/modules/goals';
import { horizonFacts, pastWindows } from '@/lib/goal-realism.mjs';
import { TYPE_LABEL } from '@/modules/suggestions';
import { getDayPlan } from '@/modules/dayplan';
import { getLeaks } from '@/modules/leaks';
import { getTourist } from '@/modules/tourist';
import { TouristCard } from './tourist-card';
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
    items: await getInbox(db, asOf, 'decisions'),
    quality: await getDataQuality(db),
    calls: await getCalls(db, asOf),
    personal: await getOwnTemplate(db, 'personal'),
    target: await getDailyTarget(db, asOf),
    effects: owner ? await getActionEffects(db, TYPE_LABEL) : null,
    history: owner ? await getGoalHistory(db, asOf) : null,
    };
    // the goal set (3, 6 or 12 months), else the horizon the store's history can carry (never a single month)
    const goal = await getActiveGoal(db, asOf, d.history ? horizonFacts(d.history).recommended : 3);
    return { ...d, goals: [goal], plan: await getDayPlan(db, asOf, goal, d.calls.list.length) };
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


      <section className="kpis home-kpis" aria-label="این هفته، در برابر هفته قبل">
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
      <p className="kpis-vs">▲▼ نسبت به هفته قبل</p>

      {/* one card: where the goal stands, today's steps with today's plan, and what the actions brought */}
      <GoalCockpit plan={data.goals} owner={owner} flash={goal} target={data.target} day={data.plan}
        path={{ owner, todayRevenue: Number(data.target.today_revenue), planItems: data.plan.items.length,
          planApproved: data.plan.approved != null, calls: data.calls.list.length, waiting }}
        effects={{ ...(data.effects ?? { kinds: [], messages: { count: 0, buyers: 0, net_profit: 0 } }),
          goal: data.goals[0].goal ? Number(data.goals[0].goal.target) : null }}
        windows={data.history ? pastWindows(data.history.buckets, data.goals[0].horizon) : null} />

      <CallsCard list={data.calls.list} results={data.calls.results} store={data.sellerName} own={data.personal} />

      <Inbox items={data.items} owner={owner} part="decisions" />

      {/* streamed after the top of the page: the alerts, then the rest one tap away */}
      <Suspense fallback={<p className="muted">در حال آماده کردن هشدارها…</p>}>
        <HomeAlerts claims={claims} asOf={asOf} owner={owner} />
      </Suspense>
      <Suspense fallback={null}>
        <HomeMore claims={claims} asOf={asOf} owner={owner} week={week} />
      </Suspense>
    </main>
  );
}

/** The alerts (the slower checks: forecasts, competitors, prices), streamed after the decisions. */
async function HomeAlerts({ claims, asOf, owner }: { claims: TenantClaims; asOf: string; owner: boolean }) {
  const items = await withTenant(claims, (db) => getInbox(db, asOf, 'alerts'));
  return <Inbox items={items} owner={owner} part="alerts" />;
}

/** One tap away: money waiting, the tourist season, the week in plain words (computed after the top of the page). */
async function HomeMore({ claims, asOf, owner, week }: { claims: TenantClaims; asOf: string; owner: boolean; week: ReturnType<typeof explainSales> }) {
  const d = await withTenant(claims, async (db) => ({
    money: await getMoneyOnTable(db, asOf, owner), leaks: owner ? await getLeaks(db, asOf) : null, tourist: await getTourist(db, asOf, { seasonOnly: true }),
  }));
  return (
    <details className="home-more">
      <summary>بیشتر: پول خوابیده، فصل گردشگری، این هفته به زبان ساده</summary>
      <MoneyCard m={d.money} leaks={d.leaks} />
      <TouristCard inSeason={d.tourist.inSeason} favorites={d.tourist.favorites} />
      <PlainSummary title="این هفته به زبان ساده" tone={week.tone} headline={week.headline} reasons={week.reasons} next={week.next} link={week.link}>
        <p className="muted" style={{ margin: 0 }}><Link href="/goal?tab=week">سود این هفته در برابر یک هفته معمول، و سهم تعداد فاکتور، سبد و حاشیه سود</Link></p>
      </PlainSummary>
    </details>
  );
}
