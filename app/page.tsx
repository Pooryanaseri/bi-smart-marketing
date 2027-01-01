import {RealGrowth} from './real-growth';
import { Opened } from './service-review/opened';
import {FilterLink} from './filter-link';
import {duePlans} from "@/modules/support/reviews";
import {approvedIssues} from '@/modules/support/confirmation';
import { todayFindings } from '@/modules/support/today-findings';
import home from './profit-progress.module.css';
import {Appointments} from './support/appointments';
import { todayContext } from '@/modules/acquisition/shop-floor';
import {AcquisitionToday} from './acquisition/today';
import { displayPulse, readPulse } from './growth/pulse';
import { dailyPace } from '@/lib/growth-target';
import { activity } from '@/modules/coaching/target-data';
import { GrowthBrief } from './growth/brief';
import { readJournal } from '@/modules/coaching';
import Link from 'next/link';
import { Suspense } from 'react';
import type { TenantClaims } from '@/lib/auth';
import { getSessionClaims } from '@/lib/auth';
import { withTenant } from '@/lib/db';
import { analyticsAsOf } from '@/lib/as-of';
import { faInt, faDate, faTomanCompact } from '@/lib/format';
import { getDataQuality } from '@/modules/ingestion';
import { getWeeklySalesComparison } from '@/modules/profitability';
import { getInbox } from '@/modules/today';
import { getMoneyOnTable } from '@/modules/money';
import { MoneyCard } from './money-card';
import { InstallApp } from './install-app';
import { CallsCard } from './calls-card';
import { getCalls } from '@/modules/calls';
import { getOwnTemplate } from '@/modules/messages';
import { getDailyTarget } from '@/modules/target';
import { ProfitProgress } from './profit-progress';
import { GoalCockpit } from './goal-cockpit';
import { goalPreview,getActionEffects, getActiveGoal, getGoalHistory } from '@/modules/goals';
import { horizonFacts, pastWindows } from '@/lib/goal-realism.mjs';
import { TYPE_LABEL } from '@/modules/suggestions';
import { getDayPlan } from '@/modules/dayplan';
import { getLeaks } from '@/modules/leaks';
import { getTourist } from '@/modules/tourist';
import { TouristCard } from './tourist-card';
import { AccessInactive, QualityNotice, SignedOut, StaleNotice } from './home-states';
import { baleEnabled } from '@/lib/bale.mjs';
import { Inbox } from './inbox';
import { Delta } from './sales-section';
import { greeting, PlainSummary } from './plain-summary';
import { explainSales } from '@/lib/explain.mjs';
import { BRAND } from '@/lib/brand.mjs';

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

export default async function HomePage({ searchParams }: { searchParams: Promise<{ journey?:string; done?: string; goal?: string; demo?: string; follow?: string; more?: string; why?: string }> }) {
  const claims = await getSessionClaims('/');
  if (!claims) { const sp = await searchParams; return <SignedOut demo={sp.demo} why={sp.why} />; }
  const asOf = analyticsAsOf();
  if (claims.seller_role==='staff') return <main className="shell">
    <h1>امروز</h1><p>فروش و پیگیری مشتریان</p>
    <Link className="btn btn-primary" href="/sell">ثبت فروش</Link>{' '}
    <Link className="btn" href="/sell#missed">ثبت عدم خرید</Link>{' '}<Link className="btn" href="/inquiries#manual-h">صف پیگیری</Link>{' '}
    <Link className="btn" href="/customers">جست‌وجوی مشتری</Link>
  </main>;
  const owner = claims.seller_role === 'owner';
  const { journey:fromJourney, done, goal, more, follow } = await searchParams;
  const expanded = !owner || !!goal || more === '1';
  const main = withTenant(claims, async (db) => {
    const growth = expanded && owner ? await readJournal(db, true) : null;
    const calls = expanded || done || follow==='1' ? await getCalls(db, asOf):null;
    const context = owner ? await todayContext(db,asOf) : null;
    const limits = context?.limits;
    const issues=owner?await approvedIssues(db):[];
    const canMessage = owner && !limits?.contacts && !limits?.noSms;
    return {
    hasProducts: !owner || (await db.query("select exists(select from public.products where seller_id=app.current_seller_id() and is_active) ok")).rows[0].ok,
    focus:issues[0]??null,
    meeting:owner?(await db.query("select answers->>'nextMeeting' as day,answers->>'nextTime' as clock from public.store_interviews where seller_id=app.current_seller_id() order by started desc,id desc limit 1")).rows[0]:null,
    reviewed:owner?await duePlans(db,asOf,issues):[],
    diagnosis:owner ? await todayFindings(db,asOf) : null,
    growth, pulse: await readPulse(db, growth),
    sellerName: context?.name ?? (await db.query<{ name: string }>('SELECT name FROM public.sellers LIMIT 1')).rows[0]?.name ?? '—',
    week: await getWeeklySalesComparison(db, asOf),
    coached:owner&&(await db.query("SELECT app.review_authority()='support' ok")).rows[0].ok,
    items: await getInbox(db, asOf, 'decisions'),
    quality: await getDataQuality(db),
    calls: !calls||canMessage ? calls : {...calls,list:[]},
    personal: calls?await getOwnTemplate(db, 'personal'):null,
    target: expanded?await getDailyTarget(db, asOf):null,
    // the morning brief (0136) is off until the owner turns it on: offered here, one line, until it is
    briefOn: owner ? Boolean((await db.query<{ on: boolean }>('SELECT owner_notify_enabled AND owner_brief_enabled AS on FROM public.messaging_settings')).rows[0]?.on) : true,
    };
  });
  // the goal card is the slow part on a large store without a nightly worker (what each tool can add): started at
  // once on its own connection and streamed into its place; the rest of the page does not wait for it
  // (no transaction waits on another while holding its connection: the day plan, which needs the calls, runs after)
  const goalPeriod = expanded ? withTenant(claims, async (db) => {
      const history = owner ? await getGoalHistory(db, asOf) : null;
      // the goal set (3, 6 or 12 months), else the horizon the store's history can carry (never a single month)
      const active = await getActiveGoal(db, asOf, history ? horizonFacts(history).recommended : 3);
      const pace = owner && (active.revenue.target || active.goal) ? dailyPace(active, await activity(db, asOf)) : null;
      return { history, active, pace };
  }) : null;
  const preview=goalPeriod??withTenant(claims,async db=>({active:await goalPreview(db,asOf)}));
  const goalCard = goalPeriod ? (async () => {
    const g = await goalPeriod;
    const { calls } = await main;
    if(!calls)throw Error("missing day plan context");
    const details = await withTenant(claims, async (db) => ({
      effects: owner ? await getActionEffects(db, TYPE_LABEL, calls.results) : null,
      plan: await getDayPlan(db, asOf, g.active, calls.list.length),
    }));
    return { ...details, history: g.history, goals: [g.active] };
  })() : null;
  goalCard?.catch(() => undefined);                              // awaited (and its error shown) by GoalSection
  const data = await main;
  // a valid token without an active membership (revoked user / suspended seller) sees no seller row at all
  if (data.sellerName === '—') return <AccessInactive />;
  const c = data.week.current, p = data.week.previous;
  const waiting = data.items.filter((i) => i.decidable).length;
  const review=data.diagnosis;
  const actions=[...data.reviewed.map(v=>({...v,url:'/decisions#r-'+v.id})),...(review?.actions??[]).map(v=>({...v,url:'/growth/diagnosis?review='+v.id+'#issue-'+v.id}))];
  const task=(item:typeof actions[number])=><Link className={home.review} key={item.url} href={item.url}><span><strong>{item.action}</strong><small>مسئول · {item.person}</small></span><b>ثبت نتیجه ←</b></Link>;
  const focus=data.focus;
  const metric=focus&&({
    return:'مشتریان قبلی که خرید کردند · '+faInt(c.customers-c.new_customers),
    basket:'میانگین فاکتور · '+(c.aov==null?'—':faTomanCompact(c.aov)),
    reach:'مشتری جدید · '+faInt(c.new_customers),
    margin:'سود نسبت به فروش · '+(c.revenue>0?(100*c.net_profit/c.revenue).toLocaleString('fa-IR',{maximumFractionDigits:1})+'٪':'—'),
    sales:'تعداد فاکتور · '+faInt(c.orders),
  } as Record<string,string>)[focus.topic];
  const week = explainSales(c, p, { period: 'هفته', vs: 'هفته قبل' });

  return (
    <main className="shell agile-home">
      <header className={"topbar "+home.toolbar}>
        <div>
          <div className={home.greet}>{greeting()}، {data.sellerName} 👋</div>
          <h1>امروز <small>{faDate(asOf)}</small></h1>
        </div>
      </header>

      <Suspense fallback={<section className={home.card} aria-busy="true"><h2>هدف درآمد فروش</h2><p role="status">در حال محاسبهٔ پیشرفت هدف…</p></section>}>
        <ProfitProgress period={preview} owner={owner} />
      </Suspense>
      <RealGrowth claims={claims} start={preview.then(p=>p.active.month_start)} mode="today" />

      <nav className={home.quick} aria-label="ثبت سریع">
        <Link href={data.hasProducts?'/sell':'/sell#first-product'} className="btn btn-primary">{data.hasProducts?'ثبت فروش':'افزودن اولین کالا'}</Link>
        {claims.seller_role!=='support'&&<Link href="/sell#missed" className="btn">عدم خرید</Link>}
        {owner?<><Link href="/accounting?tab=money#expense" className="btn">هزینه</Link><Link href="/accounting?tab=money#receipt" className="btn">دریافت</Link></>:<Link href="/inquiries" className="btn">درخواست مشتری</Link>}
      </nav>
      {owner&&<section className={home.block}>
       <h2 id="work-today">کارهای امروز</h2>
       {actions.slice(0,3).map(task)}
       {actions.length>3&&<details><summary>{faInt(actions.length-3)} کار دیگر</summary>{actions.slice(3).map(task)}</details>}
       {!actions.length&&!data.quality.last_purchase_at&&<p>اگر سابقه داری، <Link href="/import">فایل فروش را وارد کن</Link>. <Link href="/service-review">انتخاب مسیر شروع</Link></p>}
       {!actions.length&&!!data.quality.last_purchase_at&&(review&&!review.started?<Link className="btn" href="/growth/diagnosis">شروع عارضه‌یابی با مربی</Link>:<Link href="/decisions">مشاهده پیشنهادها و وضعیت تأیید</Link>)}
       {goalCard ? <div id="day-details"><details className="home-more" open>

        <summary>برنامه روزانه و جزئیات هدف</summary>
        <Suspense fallback={<GoalWaiting />}><GoalSection goalCard={goalCard} owner={owner} flash={goal} target={data.target!} calls={data.calls!.list.length} waiting={waiting}/></Suspense>
       </details>
       <details className="home-more"><summary>پیگیری جذب مشتری</summary><Suspense fallback={null}>{goalPeriod!.then(({active})=><AcquisitionToday claims={claims} day={asOf} goal={active}/>)}</Suspense><Link href="/acquisition">برنامه جذب مشتری</Link></details></div> : <details><summary>سایر کارها</summary><p><FilterLink href="/?more=1#day-details">برنامه روزانه و پیگیری جذب مشتری</FilterLink></p><Link href="/growth/diagnosis">عارضه‌یابی با مربی</Link></details>}
      </section>}
      <section className={home.block}><h2>نیازمند توجه</h2>
      {data.meeting?.day>=asOf&&<Link className={home.review} href="/growth#human">جلسه با مربی · {faDate(data.meeting.day)} {data.meeting.clock}</Link>}
      {review?.pending && <Link className={home.review} href={'/growth/diagnosis?review='+review.pending+'#issue-'+review.pending}>عارضه منتظر بررسی و تأیید شماست</Link>}
      {review?.id && review.due && <Link className={home.review} href={'/growth/diagnosis?review='+review.id+'#issue-'+review.id}>
        <span><strong>{review.due<asOf?'مرور عقب‌افتاده':'موعد مرور امروز'} · {review.title}</strong>
        <small>{faDate(review.due)}{review.count>1?' · '+faInt(review.count-1)+' مورد دیگر هم موعد مرورشان رسیده است':''}</small></span>
        <b>بررسی نتیجه ←</b>
      </Link>}
      {owner&&<Appointments claims={claims}/>}
      {done && DONE[done] && <p className="notice" role="status">{DONE[done]}</p>}
      <details className="home-more"><summary>وضعیت ثبت و کیفیت داده‌ها</summary><StaleNotice lastPurchaseAt={data.quality.last_purchase_at ?? null} asOf={asOf} bale={baleEnabled()} />
      <QualityNotice q={data.quality} /></details>



      <details id="follow-up" className="home-more" open={!owner || !!done || follow==='1'}>
        <summary>پیگیری مشتریان {data.calls&&faInt(data.calls.list.length)} و تصمیم‌های منتظر تأیید ({faInt(waiting)})</summary>
        {data.calls?<>{data.calls.list.length === 0 && <p id={data.calls.results.calls === 0 && data.calls.results.messages === 0 ? 'calls-h' : undefined} className="muted">امروز مشتری‌ای برای پیگیری پیشنهاد نشده است.</p>}
        {fromJourney==='1'&&data.calls.list.length>0&&<Opened path="history"/>}<CallsCard list={data.calls.list} results={data.calls.results} store={data.sellerName} own={data.personal} /></>:<FilterLink id="load-calls" href="/?follow=1#follow-up">نمایش فهرست تماس و نتیجه پیگیری</FilterLink>}
      {data.items.length > 0 && <Inbox coached={data.coached} items={data.items} owner={owner} part="decisions" />}
      </details>
      <Suspense fallback={null}><HomeAlerts claims={claims} asOf={asOf} owner={owner} /></Suspense>
      </section>
      <details className="home-more">
        <summary>۷ روز کامل اخیر · فروش {faTomanCompact(c.revenue)} · سود {faTomanCompact(c.net_profit)}</summary>
      {focus&&<Link className={home.review} href={'/decisions?issue='+focus.id}><span>{focus.title}<small>{metric||focus.metric||'مرور برنامه و نتیجه'}</small></span></Link>}
        <section className="kpis home-kpis" aria-label="این هفته، در برابر هفته قبل">
          <div className="kpi primary">
            <div className="kpi-label">فروش ۷ روز اخیر</div>
            <div className="kpi-value">{faTomanCompact(c.revenue)}</div>
            <Delta cur={c.revenue} prev={p.revenue} vs="هفته قبل" />
          </div>
          <div className="kpi success">
            <div className="kpi-label">سود حاصل از فروش ۷ روز اخیر</div>
            <div className="kpi-value">{faTomanCompact(c.net_profit)}</div>
            <Delta cur={c.net_profit} prev={p.net_profit} vs="هفته قبل" />
          </div>
        </section>
        <p className="kpis-vs">▲▼ نسبت به هفته قبل</p>
        <Link href="/report">مشاهده گزارش فروشگاه</Link>
      </details>
      <Link href="/assistant" className="home-ask">
        <span aria-hidden style={{ fontSize: 24 }}>💬</span>
        <span className="ha-q"><strong>{BRAND.assistant}</strong><small>{BRAND.assistantLine}: «امروز چی بفروشم؟»، «به کی زنگ بزنم؟»، «چی سفارش بدم؟»</small></span>
        <span className="ha-go">بپرس</span>
      </Link>
      {expanded?<details id="more-tools" open className="home-more"><summary>ابزارهای بیشتر و جزئیات عملکرد</summary>
      {!owner&&goalCard&&<Suspense fallback={<GoalWaiting />}><GoalSection goalCard={goalCard} owner={owner} flash={goal} target={data.target!} calls={data.calls!.list.length} waiting={waiting}/></Suspense>}
      {owner&&<Suspense fallback={null}>{goalPeriod!.then(({active})=><GrowthBrief journal={data.growth} pulse={displayPulse(data.pulse,data.growth,active)}/>)}</Suspense>}
      {!data.briefOn && (
        <p className="brief-offer"><span aria-hidden>📩</span> هر صبح فروش و سود دیروز و کار امروز را در {baleEnabled() ? 'بله یا پیامک' : 'پیامک'} بگیرید.{' '}
          <Link href="/settings#notify-h">روشن کردن خلاصه صبح</Link></p>
      )}
      <InstallApp />
      <Suspense fallback={null}>
        <HomeMore claims={claims} asOf={asOf} owner={owner} week={week} />
      </Suspense>
      </details>:<FilterLink href="/?more=1#more-tools">ابزارهای بیشتر و جزئیات عملکرد</FilterLink>}
    </main>
  );
}

/** The alerts (the slower checks: forecasts, competitors, prices), streamed after the decisions. */
async function HomeAlerts({ claims, asOf, owner }: { claims: TenantClaims; asOf: string; owner: boolean }) {
  const items = await withTenant(claims, (db) => getInbox(db, asOf, 'alerts'));
  return items.length || !owner ? <Inbox items={items} owner={owner} part="alerts" /> : null;
}

/** One tap away: money waiting, the tourist season, the week in plain words (computed after the top of the page). */
async function HomeMore({ claims, asOf, owner, week }: { claims: TenantClaims; asOf: string; owner: boolean; week: ReturnType<typeof explainSales> }) {
  const d = await withTenant(claims, async (db) => ({
    money: await getMoneyOnTable(db, asOf, owner), leaks: owner ? await getLeaks(db, asOf) : null, tourist: await getTourist(db, asOf, { seasonOnly: true }),
  }));
  return (
    <details className="home-more">
      <summary>پول خوابیده و توضیح عملکرد هفته</summary>
      <MoneyCard m={d.money} leaks={d.leaks} />
      <TouristCard inSeason={d.tourist.inSeason} favorites={d.tourist.favorites} />
      <PlainSummary title="این هفته به زبان ساده" tone={week.tone} headline={week.headline} reasons={week.reasons} next={week.next} link={week.link}>
        <p className="muted" style={{ margin: 0 }}><Link href="/goal?tab=week">سود این هفته در برابر یک هفته معمول، و سهم تعداد فاکتور، سبد و حاشیه سود</Link></p>
      </PlainSummary>
    </details>
  );
}

/** The goal card: where the goal stands, today's steps with today's plan, and what the actions brought. */
async function GoalSection({ goalCard, owner, flash, target, calls, waiting }: {
  goalCard: Promise<{ effects: Awaited<ReturnType<typeof getActionEffects>> | null; history: Awaited<ReturnType<typeof getGoalHistory>> | null;
    goals: Awaited<ReturnType<typeof getActiveGoal>>[]; plan: Awaited<ReturnType<typeof getDayPlan>> }>;
  owner: boolean; flash?: string; target: Awaited<ReturnType<typeof getDailyTarget>>; calls: number; waiting: number;
}) {
  const g = await goalCard;
  return (
    <GoalCockpit plan={g.goals} owner={owner} flash={flash} target={target} day={g.plan}
      path={{ owner, todayRevenue: Number(target.today_revenue), planItems: g.plan.items.length,
        planApproved: g.plan.approved != null, calls, waiting }}
      effects={{ ...(g.effects ?? { kinds: [], messages: { count: 0, buyers: 0, net_profit: 0 } }),
        goal: g.goals[0].goal ? Number(g.goals[0].goal.target) : null }}
      windows={g.history ? pastWindows(g.history.buckets, g.goals[0].horizon) : null} />
  );
}

/** Where the goal card will be, while it is worked out. */
function GoalWaiting() {
  return (
    <section className="card goal-card cockpit" aria-busy="true">
      <div className="card-body" style={{ display: 'grid', gap: 10 }}>
        <h2 style={{ margin: 0 }}>🎯 هدف و کار امروز</h2>
        <p className="muted" role="status" style={{ margin: 0 }}>در حال آماده کردن هدف و کارهای امروز…</p>
        <div className="skeleton skeleton-line" style={{ inlineSize: '100%' }} />
        <div className="skeleton skeleton-block" style={{ blockSize: 120 }} />
      </div>
    </section>
  );
}
