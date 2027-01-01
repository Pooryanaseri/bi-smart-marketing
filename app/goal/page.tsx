import {RealGrowth} from '../real-growth';
import {LaunchCard} from '../launch';
import {launch} from '@/modules/acquisition/launch';
import { goalChoice } from '@/modules/goals';
import { choosePrimary } from './revenue-action';
import { RevenueCard } from './revenue-card';
import Link from 'next/link';
import { redirect } from 'next/navigation';
import { getSessionClaims, seesOwnerViews } from '@/lib/auth';
import { withTenant } from '@/lib/db';
import { analyticsAsOf } from '@/lib/as-of';
import { toman } from '@/lib/explain.mjs';
import { faDate, faInt } from '@/lib/format';
import { basisText, countedText, fitDay, GOAL_PROMISE, goalSteps, minutesText, scorecardRows, goalVerdict, HORIZON_FA, HORIZONS, pct, proposalLine, TOOLS } from '@/lib/goal.mjs';
import { activeHorizon, getGoalCosts, getGoalExecution, getGoalHistory, getGoalNavigation, getGoalPlan, getGoalRecording, getGoalScorecard, getSuccessCandidates, jalaliName } from '@/modules/goals';
import { horizonFacts, judgeTarget, pastWindows } from '@/lib/goal-realism.mjs';
import { GoalTargetInput } from '../goal-target-input';
import { getCallList } from '@/modules/calls';
import { getScoreboard } from '@/modules/team';
import { whyWeek, money as wMoney, type WeekDrivers } from '@/lib/whyweek.mjs';
import { WHATIF_LEVERS, whatIf, type WhatIfBase, type WhatIfKey, type WhatIfTerm } from '@/lib/whatif.mjs';
import { ownerMinutesAction, profitGoalAction, successCardAction } from '../actions';
import { FA_DIGITS, latinDigit } from '@/lib/digits.mjs';
import { FilterLink } from '../filter-link';

export const dynamic = 'force-dynamic';

/** an old link or a filled-in what-if (w_… in the query) opens its tab */
const keysAsked = (sp: Record<string, string | undefined>) => Object.keys(sp).some((k) => k.startsWith('w_') && sp[k]);

/**
 * «هدف سود» (0140, 0141): 3, 6 and 12 months (a single month is too short to judge). Per horizon: the goal in % reached against % of time gone,
 * the growth aimed and at today's pace, against last year; where the proposal comes from (every tool of the app with
 * its basis, GR-09); the owner's own figure; today's steps; past periods with their achievement %.
 */
export default async function GoalPage({ searchParams }: { searchParams: Promise<Record<string, string | undefined>> }) {
  const claims = await getSessionClaims('/goal');
  if (!claims) redirect('/');
  const owner = claims.seller_role === 'owner';
  const seesAll = seesOwnerViews(claims);   // 0183: the supporter reads the whole team's share
  const sp = await searchParams;
  const asOf = analyticsAsOf();
  // Honour an explicit period, otherwise open the same period as the dashboard.
  const { hist, facts, h, trial, pick } = await withTenant(claims, async (db) => {
    const hist = await getGoalHistory(db, asOf);
    const facts = horizonFacts(hist);
    const requested = Number(sp.h);
    const h = HORIZONS.includes(requested) ? requested : await activeHorizon(db, asOf, owner ? facts.recommended : 3);
    return { hist, facts, h, trial:owner?await launch(db,asOf):null, pick:owner?await goalChoice(db):undefined };
  });
  // the page leads with the goal; the rest one tab each (one open at a time: a short page on the phone)
  const TABS = [['how', 'راه رسیدن'], ['whatif', 'اگر…'], ['week', 'این هفته'], ['team', 'سهم تیم'], ['history', 'کارنامه']] as const;
  const tab = (TABS.find(([k]) => k === sp.tab)?.[0] ?? (keysAsked(sp) ? 'whatif' : 'how')) as (typeof TABS)[number][0];
  const { s, navigation, callsToday, board, wBase, drivers, card, minutes, exec, rec, costs, wins } = await withTenant(claims, async (db) => {
    const [s] = await getGoalPlan(db, asOf, [h]);
    const navigation = await getGoalNavigation(db, asOf, s);
    const wBase: WhatIfBase | null = tab === 'whatif' ? (await db.query('SELECT public.whatif_baseline($1::date) AS b', [asOf])).rows[0].b : null;
    const drivers: WeekDrivers | null = tab === 'week' ? (await db.query('SELECT public.week_drivers($1::date) AS d', [asOf])).rows[0].d : null;
    return { s, navigation, callsToday: tab === 'how' ? (await getCallList(db, asOf)).length : 0, board: tab === 'team' ? await getScoreboard(db, s.month_start, asOf) : [], wBase, drivers,
      // «کارنامه ابزارها»: only on its tab (0173)
      card: tab === 'history' ? await getGoalScorecard(db, asOf, 30) : null,
      // 0175: the owner's minutes a day for these steps
      minutes: tab === 'how' ? (await db.query<{ m: number | null }>('SELECT owner_minutes_per_day AS m FROM public.analytics_settings')).rows[0]?.m ?? null : null,
      // 0190: how the recovery was carried out on the days behind the internal line
      exec: await getGoalExecution(db, asOf),
      // 0196: the sales recorded in full; the profit after the store's costs (the owner and the supporter)
      rec: seesAll ? await getGoalRecording(db, asOf) : null,
      costs: seesAll ? await getGoalCosts(db, s.month_start, s.month_end, asOf) : null,
      // 0197: reached goals the owner may share
      wins: tab === 'history' && owner ? await getSuccessCandidates(db, asOf) : [] };
  });
  const p = s.proposal;
  const v = goalVerdict(s);
  const windows = pastWindows(hist.buckets, h);
  const fit = s.goal ? judgeTarget(Number(s.goal.target), p, windows) : null;
  const LEVEL = { high: ['success', 'قابل اتکا'], medium: ['warning', 'شاهد کم'], low: ['neutral', 'داده کافی نیست'] } as const;
  // one list: each lever with today's step for it (goalSteps), plus dead stock (cash, not counted in the goal)
  const steps = goalSteps(p, { callsToday });
  const stepOf = new Map(steps.map((x) => [x.key, x]));
  const dead = stepOf.get('dead');
  const day = fitDay(steps, minutes);
  const span = h === 1 ? 'ماه' : 'دوره';
  // «اگر…»: the owner's what-ifs from the query string (Persian digits accepted), against a month of this goal
  const keys = Object.keys(WHATIF_LEVERS) as WhatIfKey[];
  const latin = (x: string) => x.replace(FA_DIGITS, latinDigit).replace('٫', '.');
  const asked = Object.fromEntries(keys.map((k) => [k, Number(latin(String(sp[`w_${k}`] ?? '').trim())) || 0]));
  const wi = wBase && whatIf(wBase, asked, s.goal ? Number(s.goal.target) / h : null);
  const ww = drivers && whyWeek(drivers, s.goal && s.per_day_needed != null ? Number(s.per_day_needed) * 7 : null);
  const term = (t: WhatIfTerm) => `${t.label} ${t.kind === 'toman' ? toman(t.value) : t.kind === 'pct' ? pct(t.value * 100) : faInt(t.value)}`;

  return (
    <main className="shell">
      <header className="topbar">
        <div>
          <h1>هدف درآمد و سود</h1>
          <div className="muted">هدف‌ها از روی فروش واقعی خود فروشگاه؛ هر عدد با شاهدش</div>
        </div>
        <div className="topbar-actions"><Link href="/" className="btn">امروز</Link></div>
      </header>
      <RealGrowth claims={claims} start={s.month_start} mode="goal" />
      {owner&&trial&&<LaunchCard g={trial} day={asOf} store={claims.seller_id}/>}
       {owner && pick!==undefined && <details className="home-more"><summary>تغییر دوره اصلی مربی رشد</summary>
       <section className="card card-body">
        <h2>مبنای برنامه روزانه</h2>
        {pick && pick.start<=asOf && asOf<=pick.end ? <p>هدف اصلی {faInt(pick.horizon)} ماهه تا {faDate(pick.end)} · نسخه {faInt(Number(pick.version))} · ویرایش دوره‌های پشتیبان، هدف اصلی را تغییر نمی‌دهد.</p> :
        <p>{pick?'دوره انتخاب قبلی تمام شده است. ':''}تا انتخاب هدف اصلی، آخرین دوره فعال ویرایش‌شده مبناست.</p>}
        <p>درآمد اولویت فروش است و سود جدا سنجیده می‌شود. تغییر هدف اصلی می‌تواند ارزیابی تعهد باز را از کارنامه خارج کند.</p>
        {pick?.horizon===h && pick.start===s.month_start ? <strong>همین دوره مبنای کوچینگ است.</strong> : (s.goal || s.revenue.target) ?
        <form action={choosePrimary}>
         <input type="hidden" name="store" value={claims.seller_id}/><input type="hidden" name="h" value={h}/>
         <input type="hidden" name="start" value={s.month_start}/><input type="hidden" name="version" value={pick?.version??'0'}/>
         <button className="btn btn-primary">انتخاب دوره {faInt(h)} ماهه به عنوان هدف اصلی</button>
        </form> : <small>برای انتخاب این دوره ابتدا هدف درآمد یا سود ثبت کنید.</small>}
      </section>
      </details>}
      {owner && <Link className="btn" href="/growth">برنامه رشد برای هدف فعال</Link>}
      <nav className="goal-tabs" aria-label="دوره هدف">
        {navigation.map((x) => (
          <FilterLink key={x.horizon} href={`/goal?h=${x.horizon}`} className="btn" aria-current={x.horizon === h ? 'page' : undefined}>
            {x.horizon === facts.recommended ? '⭐ ' : ''}{HORIZON_FA[x.horizon]}{x.revenuePct !== null ? ` · درآمد ${pct(x.revenuePct)}` : ''}{x.profitPct != null ? ` · سود ${pct(x.profitPct)}` : ''}
          </FilterLink>
        ))}
      </nav>
      <div className="card card-body">
        {sp.goal === 'revenue' && <p role="status">هدف درآمد ثبت شد.</p>}
        <RevenueCard s={s} owner={owner} edit/>
        {seesAll && <Link href={`/goal/decisions?h=${h}`}>مقایسه اقدامات با وقت و بودجه و بررسی نتیجه فروش</Link>}
      </div>
      <details className="card" style={{ marginBlockEnd: 16 }}>
        <summary className="card-body"><strong id="span-h">کدام دوره؟</strong> <span className="muted">پیشنهاد اپ: ⭐ {HORIZON_FA[facts.recommended]} (از روی سابقه فروشگاه)</span></summary>
        <div className="card-body" style={{ display: 'grid', gap: 8, paddingBlockStart: 0 }}>
          <p style={{ margin: 0 }}><strong>{facts.why}</strong></p>
          <ul style={{ margin: 0, paddingInlineStart: 18, display: 'grid', gap: 4 }}>
            {facts.horizons.map((x) => (
              <li key={x.months}>
                <FilterLink href={`/goal?h=${x.months}`} className="tap-link">{HORIZON_FA[x.months]}</FilterLink>{' '}
                <span className={`badge ${LEVEL[x.level][0]}`}>{LEVEL[x.level][1]}</span>{' '}
                <span className="muted">{x.evidence}.</span>
              </li>
            ))}
          </ul>
          {facts.volatility && <p className="muted" style={{ margin: 0 }}>{facts.volatility}</p>}
          <p className="muted" style={{ margin: 0 }}>هر دوره گذشته مثل هدف سنجیده شده: سود واقعی آن دوره در برابر روند ۹۰ روز پیش از آن. انتخاب دوره و عدد با شماست؛ اپ فقط می‌گوید داده چه می‌گوید.</p>
        </div>
      </details>
      {sp.goal === 'set' && <p className="notice" role="status">هدف ثبت شد.</p>}
      {sp.goal === 'high' && <p className="notice" role="status">هدف ثبت شد؛ ولی بیش از ۱٫۵ برابر سود معمول همان دوره است. رسیدن به آن بیشتر از ابزارهای اپ می‌خواهد (مثلاً کالای تازه، فروش آنلاین، یا قیمت‌گذاری دوباره).</p>}

      <details className="home-more" open={!!sp.goal || undefined}><summary>تعیین هدف سود و بررسی هزینه‌ها</summary>
      <section className={`card goal-card${v ? ` ${v.tone}` : ''}`} aria-labelledby="goal-h">
        <div className="card-body" style={{ display: 'grid', gap: 8 }}>
          <h2 id="goal-h" style={{ margin: 0 }}>{HORIZON_FA[h]}: {s.name}</h2>
          <p className="muted" style={{ margin: 0 }}>{GOAL_PROMISE}</p>
          <div className="muted">از {faDate(s.month_start)} تا {faDate(s.month_end)} · {faInt(s.days_elapsed)} روز گذشته، {faInt(s.days_left)} روز مانده</div>
          {s.goal ? (
            <>
              <p style={{ margin: 0, fontSize: 18 }}>هدف: <strong>{toman(s.goal.target)}</strong> سود حاصل از فروش{s.goal.growth_pct != null && <> · رشد اسمی {pct(s.goal.growth_pct)} نسبت به روند معمول</>}</p>
              {fit && <p className={`goal-fit ${fit.tone}`} style={{ margin: 0 }}><strong>این هدف: {fit.title}.</strong> {fit.detail}</p>}
              {/* 0189: the committed figure kept with the goal: what the app stands behind (and the guarantee is judged on) */}
              {s.goal.evidence?.committed != null && (
                <p style={{ margin: 0 }}>
                  هدف تعهدی اپ برای این دوره: <strong>{toman(s.goal.evidence.committed)}</strong>
                  {s.goal.evidence.committed_reach?.reached != null && <> (فروشگاه در {faInt(s.goal.evidence.committed_reach.reached)} از {faInt(s.goal.evidence.committed_reach.of)} دوره هم‌اندازه گذشته به آن رسید)</>}.
                  {Number(s.goal.target) > Number(s.goal.evidence.committed) && <span className="muted"> هدف شما بالاتر است؛ تا عدد تعهدی، اپ پاسخگوست و بالاتر از آن بلندپروازی شماست.</span>}
                </p>
              )}
              {exec && exec.behind_days > 0 && (
                <p className="muted" style={{ margin: 0 }}>
                  اجرای نقشه جبران: در {faInt(exec.acted_days)} از {faInt(exec.behind_days)} روزی که زیر برنامه (با حاشیه ۱۰٪) بودید جبران انجام شد
                  {exec.decisions_late > 0 && <>؛ {faInt(exec.decisions_late)} تصمیم بیش از یک روز منتظر مالک ماند</>}.
                </p>
              )}
              {v && (
                <>
                  <div className="target-bar" role="progressbar" aria-valuemin={0} aria-valuemax={100} aria-valuenow={v.pct} aria-label="پیشرفت هدف سود"><span style={{ inlineSize: `${v.pct}%` }} /></div>
                  <div className="kpis goal-kpis">
                    <div className="kpi primary"><div className="kpi-label">تحقق هدف سود</div><div className="kpi-value">{pct(s.achieved_pct)}</div><div className="kpi-note">{pct(s.time_pct)} زمان گذشته</div></div>
                    <div className="kpi info"><div className="kpi-label">با همین روند تا پایان {span}</div><div className="kpi-value">{v.projectedPct != null ? pct(v.projectedPct) : '—'}</div><div className="kpi-note">{v.projection != null ? toman(v.projection) : 'هنوز زود است'}</div></div>
                    <div className="kpi success"><div className="kpi-label">رشد اسمی با روند فعلی</div><div className="kpi-value">{v.projection != null ? pct(s.growth_so_far_pct) : '—'}</div><div className="kpi-note">هدف: {pct(s.goal.growth_pct)}</div></div>
                  </div>
                  <p style={{ margin: 0 }}>{v.headline}</p>
                  {v.detail && <p className="muted" style={{ margin: 0 }}>{v.detail}</p>}
                  {v.yoy && <p className="muted" style={{ margin: 0 }}>{v.yoy}</p>}
                </>
              )}
            </>
          ) : <p style={{ margin: 0 }}>هنوز هدف سود برای این دوره ثبت نشده است.
            {p.committed != null && <> هدف تعهدی: <strong>{toman(p.committed)}</strong>{p.committed_reach?.reached != null && <> (در {faInt(p.committed_reach.reached)} از {faInt(p.committed_reach.of)} دوره گذشته رسیدید)</>}؛ اپ پشت این عدد است.</>}
            {p.proposed != null && <> با اجرای کامل برنامه: <strong>{toman(p.proposed)}</strong>{p.growth_pct != null && <> (رشد اسمی {pct(p.growth_pct)})</>}.</>}</p>}
          <p className="muted" style={{ margin: 0 }}>سود حاصل از فروش یعنی فروش پس از کسر بهای کالا، تخفیف‌ها و اعتبار کیف پول مصرف‌شده، فقط از فاکتورهای معتبر (لغوشده و نامعتبر حساب نمی‌شود). «رشد» یعنی نسبت به سود معمول همین مدت با روند ۹۰ روز اخیر{p.season_basis === 'last_year' ? ' و فصل پارسال' : ''}.</p>
          {owner ? (
            <form action={profitGoalAction} className="inline-form">
              <input type="hidden" name="back" value="goal" />
              <input type="hidden" name="horizon" value={String(h)} />
              <GoalTargetInput label={`هدف سود حاصل از فروش ${HORIZON_FA[h]} (تومان)`} baseline={Number(p.baseline)}
                proposed={p.proposed == null ? null : Number(p.proposed)} windows={windows}
                defaultValue={String(s.goal?.target != null ? Math.round(Number(s.goal.target)) : p.committed ?? p.proposed ?? '')} />
              <button type="submit" className="btn btn-primary">{s.goal ? 'تغییر هدف' : 'ثبت هدف'}</button>
              {p.committed != null ? <span className="muted">تعهدی: {toman(p.committed)} · برنامه کامل: {p.proposed != null ? toman(p.proposed) : '—'}</span>
                : p.proposed != null && <span className="muted">پیشنهاد ما: {toman(p.proposed)}</span>}
            </form>
          ) : !s.goal && <p className="muted" style={{ margin: 0 }}>هدف را مالک فروشگاه تعیین می‌کند.</p>}
        </div>
      </section>

      {/* 0196: the goal is judged on recorded sales: a busy day without an invoice, or cash over the books, is said here */}
      {rec && (rec.silent_n > 0 || rec.cash_over_found) && (
        <section className="card goal-card warn" aria-labelledby="recording-h" style={{ marginBlockStart: 12 }}><div className="card-body" style={{ display: 'grid', gap: 6 }}>
          <h2 id="recording-h" style={{ margin: 0, fontSize: 17 }}>فروش کامل ثبت نشده است</h2>
          {rec.silent_n > 0 && <p style={{ margin: 0 }}>{faInt(rec.silent_n)} روز که فروشگاه معمولاً دست‌کم ۳ فاکتور دارد، هیچ فاکتوری ثبت نشده: {rec.silent_days.slice(0, 8).map((d) => faDate(d)).join('، ')}{rec.silent_n > 8 ? '، …' : ''}.</p>}
          {rec.cash_over_found && <p style={{ margin: 0 }}>شمارش صندوق بیشتر از دفتر بوده{rec.cash_over != null ? <> ({toman(rec.cash_over)})</> : ''}؛ یعنی فروشی بی‌فاکتور مانده است.</p>}
          <p className="muted" style={{ margin: 0 }}>
            هدف و پیشرفت آن فقط با فروش ثبت‌شده سنجیده می‌شود؛ روز بی‌فاکتور، عقب‌ماندگی ساختگی نشان می‌دهد و نقشه جبران را بی‌جا به کار می‌اندازد.
            {' '}<Link href="/sell" className="tap-link">ثبت فروش</Link>
          </p>
        </div></section>
      )}
      {/* 0196: the goal counts profit on invoices; what the store's costs leave of it */}
      {costs && (
        <section className="card" aria-labelledby="costs-h" style={{ marginBlockStart: 12 }}><div className="card-body" style={{ display: 'grid', gap: 6 }}>
          <h2 id="costs-h" style={{ margin: 0, fontSize: 17 }}>سود بعد از هزینه‌ها</h2>
          {costs.source === 'none' ? (
            <p style={{ margin: 0 }}>سود هدف، سود فاکتورهاست (فروش منهای قیمت خرید و تخفیف)؛ اجاره، حقوق و قبض‌ها در آن نیست.{' '}
              {owner ? <Link href="/#target-h" className="tap-link">هزینه‌های ثابت ماهانه را وارد کنید</Link> : 'مالک یا مربی می‌تواند هزینه‌های ثابت ماهانه را در صفحه «امروز» وارد کند'} تا ببینید بعد از هزینه‌ها چه می‌ماند.</p>
          ) : (
            <>
              <p style={{ margin: 0 }}>
                {faInt(costs.days)} روز از دوره: سود فاکتورها {toman(costs.profit)} منهای هزینه‌ها {toman(costs.expenses)} = <strong>{toman(costs.after)}</strong>
                {costs.after < 0 && <> (هنوز هزینه‌ها را نپوشانده)</>}.
              </p>
              {costs.period_expenses != null && s.goal && (
                <p className="muted" style={{ margin: 0 }}>
                  با همین روند، هزینه‌های کل دوره حدود {toman(costs.period_expenses)} است؛ اگر هدف {toman(s.goal.target)} برسد، بعد از هزینه‌ها حدود <strong>{toman(Number(s.goal.target) - costs.period_expenses)}</strong> می‌ماند.
                </p>
              )}
              <p className="muted" style={{ margin: 0 }}>
                {costs.source === 'books' ? 'هزینه‌ها از حسابداری (حساب‌های هزینه در همین روزها؛ قیمت خرید کالا جدا، چون در سود فاکتور هست).' : `هزینه‌ها از هزینه‌های ثابت ماهانه (${toman(costs.fixed_monthly ?? 0)}) به نسبت روز.`}
                {costs.books_owner_only && ' هزینه‌های حسابداری را فقط مالک می‌بیند.'}
              </p>
              {costs.rises.length > 0 && (
                <>
                  <strong>هزینه‌هایی که بالا رفته‌اند (برای کم کردن هزینه):</strong>
                  <ul className="muted" style={{ margin: 0, paddingInlineStart: 18 }}>
                    {costs.rises.slice(0, 5).map((x) => <li key={x.account}>{x.account}: ماهی {toman(x.now_monthly)}؛ در ۹۰ روز پیش از دوره ماهی {toman(x.before_monthly)}</li>)}
                  </ul>
                </>
              )}
            </>
          )}
        </div></section>
      )}

      </details>
      <details className="home-more" open={!!sp.tab || keysAsked(sp) || undefined}><summary>تحلیل هدف، برنامه تیم و کارنامه</summary>
      <nav className="goal-tabs goal-subtabs" aria-label="بخش‌های هدف">
        {TABS.map(([k, label]) => (
          <FilterLink key={k} href={`/goal?h=${h}&tab=${k}`} className="btn" aria-current={k === tab ? 'page' : undefined}>{label}</FilterLink>
        ))}
      </nav>

      {tab === 'how' && <section aria-labelledby="why-h" style={{ display: 'grid', gap: 12 }}>
        <div className="section-head"><h2 id="why-h" style={{ margin: 0 }}>پیشنهاد از کجا آمده؟</h2></div>
        <article className="card"><div className="card-body" style={{ display: 'grid', gap: 6 }}>
          <p style={{ margin: 0 }}>{proposalLine(p)}</p>
          <ul className="muted" style={{ margin: 0, paddingInlineStart: 18 }}>
            {p.months.map((m) => <li key={m.from}>{faDate(m.from)} تا {faDate(m.to)}: {toman(m.net_profit)} سود حاصل از فروش</li>)}
            <li>{faInt(p.orders_90)} فاکتور در ۹۰ روز اخیر؛ سود معمول هر فاکتور {toman(p.per_order)}.</li>
            {p.season_basis === 'last_year' && <li>فصل: همین بازه پارسال {pct((Number(p.season_index) - 1) * 100)} نسبت به ۹۰ روز پیش از آن تفاوت داشت؛ همین نسبت روی روند امسال اعمال شد (بین نصف تا دو برابر).</li>}
            {p.last_year != null && <li>همین بازه پارسال: {toman(p.last_year)} سود حاصل از فروش{p.growth_vs_last_year_pct != null && <>؛ پیشنهاد {pct(p.growth_vs_last_year_pct)} نسبت به آن</>}.</li>}
            <li>ابزارها، همان‌قدر که شاهد دارند (سنجیده ۱۰۰٪، دیده‌شده یا برآورد ۵۰٪، فرض ۲۵٪؛ ابزاری که ۹۰ روز به کار نرفته صفر): {toman(p.levers_total)}{p.potential_total != null && Number(p.potential_total) > Number(p.levers_total) && <> از توان کل {toman(p.potential_total)}</>}.</li>
            {p.new_store && <li>فروشگاه هنوز ۹۰ روز فروش ندارد ({faInt(p.history_days ?? 0)} روز): روند از روزهای خود فروشگاه حساب شد (دست‌کم ۳۰ روز)، و هدف تعهدی {faInt(p.new_store_pct ?? 20)}٪ پایین‌تر از آن و بدون ابزارهاست تا ابزارها در همین فروشگاه سابقه پیدا کنند.</li>}
            {p.cap != null && Number(p.levers_total) > Number(p.cap) && <li>سود اضافه حداکثر ۳۰٪ سود معمول ({toman(p.cap)}) در نظر گرفته شد تا هدف دست‌یافتنی بماند.</li>}
          </ul>
        </div></article>
        <p className="muted" style={{ margin: 0 }} id="steps-h">همه ابزارهای اپ که می‌توانند سود اضافه کنند، به ترتیب سودی که هر دقیقه وقت شما می‌آورد، با قدم امروز و مبنای عددشان (کارهای آماده امروز با یک لمس: <Link href="/#plan-h" className="tap-link">برنامه امروز</Link>). با تعیین وقت، کیمیا ترکیبی را مشخص می‌کند که در زمان شما جا شود و مجموع برآورد ماه اول آن بیشتر باشد. این سناریو فقط محدودیت زمان را می‌سنجد؛ سود مشترک اقدامات ممکن است هم‌پوشانی داشته باشد.</p>
        {owner && (
          <form action={ownerMinutesAction} className="inline-form">
            <label htmlFor="mins">روزی چند دقیقه برای این کارها دارید؟</label>
            <input id="mins" name="minutes" inputMode="numeric" defaultValue={minutes == null ? '' : minutes.toLocaleString('fa-IR', { useGrouping: false })} placeholder="مثلاً ۱۵" style={{ inlineSize: 90, flex: 'none' }} />
            <button type="submit" className="btn">ذخیره</button>
            {day.budget != null && <span className="muted">{faInt(day.fits.length)} کار در {faInt(day.used)} دقیقه از {faInt(day.budget)} دقیقه شما جا می‌شود.</span>}
            {sp.minutes === 'saved' && <span className="badge success" role="status">ذخیره شد</span>}
          </form>
        )}
        {(() => {
          // the five tools with the most profit a minute first; the rest folded (a short page on the phone)
          const sorted = [...p.levers].sort((a, b) => {
            const sa = stepOf.get(a.key), sb = stepOf.get(b.key);
            return (sb?.perMinute ?? -1) - (sa?.perMinute ?? -1) || (Number(b.monthly) + Number(b.once ?? 0)) - (Number(a.monthly) + Number(a.once ?? 0));
          });
          const card = (l: (typeof sorted)[number]) => {
          const step = stepOf.get(l.key);
          return (
            <article id={'lever-'+l.key} key={l.key} className="card"><div className="card-body goal-lever">
              <Link href={step?.href ?? TOOLS[l.key]?.href ?? '/'}><strong>{step?.title ?? TOOLS[l.key]?.label ?? l.key}</strong></Link>
              <span>{Number(l.monthly) > 0 ? <>تا <strong>{toman(l.monthly)}</strong> سود در ماه</>
                : Number(l.once ?? 0) > 0 ? <>حدود <strong>{toman(l.once)}</strong> سود یک‌باره</> : 'فعلاً سودی از این راه شمرده نمی‌شود'}</span>
              {step && step.minutes > 0 && (
                <span className="muted">{minutesText(step.minutes)} کار شما · حدود {toman(step.perMinute)} در هر دقیقه
                  {day.budget != null && day.fits.includes(step.key) && <> <span className="badge success">در وقت روزانه شما</span></>}</span>
              )}
              {step && <span className="muted">{step.why}</span>}
              <span className="muted">مبنا: {basisText(l.basis)}. {countedText(l)}</span>
            </div></article>
          );
          };
          return (
            <>
              {sorted.slice(0, 5).map(card)}
              {sorted.length > 5 && (
                <details className="goal-more">
                  <summary className="btn">ابزارهای دیگر ({faInt(sorted.length - 5)})</summary>
                  <div style={{ display: 'grid', gap: 12, marginBlockStart: 12 }}>{sorted.slice(5).map(card)}</div>
                </details>
              )}
            </>
          );
        })()}
        {dead && (
          <article className="card"><div className="card-body goal-lever">
            <Link href={dead.href}><strong>{dead.title}</strong></Link>
            <span className="muted">{dead.why}</span>
          </div></article>
        )}
      </section>}

      {tab === 'week' && ww && (ww.tone === 'none' ? <p className="muted">هنوز فروش کافی برای مقایسه این هفته با یک هفته معمول نیست.</p> : (
        <section aria-labelledby="ww-h" style={{ display: 'grid', gap: 8, marginBlockStart: 16 }}>
          <div className="section-head"><h2 id="ww-h" style={{ margin: 0 }}>چرا این هفته این‌طور شد؟</h2></div>
          <article className={`card${ww.tone === 'bad' ? ' warn' : ''}`}><div className="card-body" style={{ display: 'grid', gap: 8 }}>
            <strong>{ww.headline}</strong>
            {ww.goal && <div>{ww.goal}</div>}
            {ww.causes.length > 0 && (
              <ul style={{ margin: 0, paddingInlineStart: 18 }}>
                {ww.causes.map((c) => <li key={c.key}>{c.label}: <strong>{c.amount >= 0 ? '+' : '−'}{wMoney(c.amount)}</strong></li>)}
              </ul>
            )}
            <div className="muted">{faInt(ww.buyers.week)} خریدار در این هفته ({faInt(ww.buyers.returning)} قدیمی، {faInt(ww.buyers.new)} تازه)؛ هفته معمول {faInt(Math.round(ww.buyers.usual))}.</div>
            {ww.down.length > 0 && <div className="muted">کالاهایی که سودشان بیشتر افت کرد: {ww.down.map((p) => `${p.name} (−${wMoney(p.change)})`).join('، ')}.</div>}
            {ww.up.length > 0 && <div className="muted">کالاهایی که سودشان بیشتر شد: {ww.up.map((p) => `${p.name} (+${wMoney(p.change)})`).join('، ')}.</div>}
            {ww.next && <div><Link href={ww.next.link}>{ww.next.text}</Link></div>}
            <div className="muted">هفته = ۷ روز تا امروز؛ هفته معمول = میانگین ۱۲ هفته قبل از آن؛ فقط فاکتورهای معتبر. سه عامل با هم دقیقاً برابر تغییر سود است (تعداد فاکتور × میانگین فاکتور × حاشیه سود). شنبه‌ها خلاصه‌اش در پیام صبح می‌آید.</div>
          </div></article>
        </section>
      ))}

      {tab === 'whatif' && wBase && wi && <section aria-labelledby="wi-h" style={{ display: 'grid', gap: 12, marginBlockStart: 16 }}>
        <div className="section-head"><h2 id="wi-h" style={{ margin: 0 }}>اگر… (ماشین‌حساب سود)</h2></div>
        <p className="muted" style={{ margin: 0 }}>
          یک ماه معمول شما (۹۰ روز اخیر تقسیم بر ۳، فقط فاکتورهای معتبر): فروش {toman(wBase.revenue)}، سود حاصل از فروش {toman(wBase.net_profit)}.
          {' '}عددها را عوض کنید تا ببینید سود ماه چقدر می‌شود{s.goal ? ` و چند درصد هدف ماهانه (${toman(Number(s.goal.target) / h)}) را می‌پوشاند` : ''}.
        </p>
        <form method="get" action="/goal" className="card"><div className="card-body" style={{ display: 'grid', gap: 8 }}>
          <input type="hidden" name="h" value={h} />
          <input type="hidden" name="tab" value="whatif" />
          {keys.map((k) => (
            <label key={k} className="inline-form">{WHATIF_LEVERS[k].label}
              <input name={`w_${k}`} inputMode="decimal" defaultValue={wi.input[k] ? String(wi.input[k]) : ''} placeholder="۰" style={{ inlineSize: 80 }} />
              <span className="muted">{WHATIF_LEVERS[k].unit}</span>
            </label>
          ))}
          <button type="submit" className="btn btn-primary">حساب کن</button>
        </div></form>
        {wi.levers.length > 0 && (
          <article className="card" aria-live="polite"><div className="card-body" style={{ display: 'grid', gap: 8 }}>
            <strong>سود ماه: {toman(wi.month)}{wi.growthPct != null && ` (${pct(wi.growthPct * 100)} بیشتر)`}</strong>
            {wi.goalPct != null && <div>{wi.gap ? `${pct(wi.goalPct * 100)} هدف ماهانه؛ ${toman(wi.gap)} دیگر کم است.` : `به هدف ماهانه می‌رسد (${pct(wi.goalPct * 100)}).`}</div>}
            <ul style={{ margin: 0, paddingInlineStart: 18 }}>
              {wi.levers.map((l) => (
                <li key={l.key}><strong>{WHATIF_LEVERS[l.key].label}: {toman(l.gain)}</strong>
                  <span className="muted"> = {l.terms.map(term).join(' × ')} · فرض: {l.assumption}
                    {l.breakEvenDrop != null && ` · اگر تعداد فروش بیش از ${pct(l.breakEvenDrop * 100)} کم شود، این سود از بین می‌رود`}</span></li>
              ))}
            </ul>
            <div className="muted">تخمین است، نه قول؛ با اقدام‌های «قدم‌های امروز» و کمپین‌های با گروه مقایسه، نتیجه واقعی اندازه گرفته می‌شود.</div>
          </div></article>
        )}

      </section>}

      {tab === 'team' && <section aria-labelledby="team-h" style={{ display: 'grid', gap: 12, marginBlockStart: 16 }}>
        <div className="section-head"><h2 id="team-h" style={{ margin: 0 }}>{seesAll ? 'تیم فروش: سهم هر نفر از سود این دوره' : 'سهم شما از سود این دوره'}</h2></div>
        {board.length === 0 ? <p className="muted">هنوز در این دوره فروشی ثبت نشده است.</p> : (
          <div className="card"><div className="table-wrap"><table className="table-stack">
            <thead><tr><th scope="col">فروشنده</th><th scope="col" className="num">سود حاصل از فروش</th><th scope="col" className="num">سهم از سود</th>{s.goal && <th scope="col" className="num">سهم از هدف</th>}
              <th scope="col" className="num">فاکتور</th><th scope="col" className="num">مشتری شناخته</th><th scope="col" className="num">پیشنهاد سر صندوق</th><th scope="col" className="num">تخفیف دستی</th></tr></thead>
            <tbody>{board.map((r, k) => (
              <tr key={r.user_id ?? 'system'}>
                <td>{r.user_id == null ? <span className="muted">ورود فایل و سیستم</span> : <>{r.display_name ?? (r.role === 'owner' ? 'مالک' : r.role === 'support' ? 'مربی' : `کارمند ${faInt(k + 1)}`)}{r.is_me && <span className="muted"> (شما)</span>}</>}</td>
                <td className="num">{toman(r.net_profit)}</td>
                <td className="num">{r.profit_share == null ? '—' : pct(r.profit_share * 100)}</td>
                {s.goal && <td className="num">{pct((r.net_profit / Number(s.goal.target)) * 100)}</td>}
                <td className="num">{faInt(r.invoices)}</td>
                <td className="num">{pct(r.identified_share * 100)}</td>
                <td className="num">{r.addons_shown ? `${faInt(r.addons_accepted)} از ${faInt(r.addons_shown)}` : '—'}</td>
                <td className="num">{r.manual_discount > 0 ? `${toman(r.manual_discount)} (${pct((r.discount_share ?? 0) * 100)})` : '—'}</td>
              </tr>
            ))}</tbody>
          </table></div></div>
        )}
        <p className="muted" style={{ margin: 0 }}>از روی اینکه هر فاکتور را چه کسی ثبت کرده؛ فقط فاکتورهای معتبر. «مشتری شناخته» یعنی فاکتور به نام مشتری ثبت شده و او در یادآوری‌ها و پیشنهادها هست. نام هر نفر را در «تیم» بگذارید.{seesAll ? '' : ' فقط سهم خودتان را می‌بینید.'}</p>

      </section>}

      {tab === 'history' && card && <section aria-labelledby="card-h" style={{ display: 'grid', gap: 12, marginBlockStart: 16 }}>
        <div className="section-head"><h2 id="card-h" style={{ margin: 0 }}>کارنامه ابزارها: ۳۰ روز اخیر</h2>
          <span className="muted">{card.promise_as_of ? `قول‌ها از ${jalaliName(card.promise_as_of)}` : 'قول‌ها از امروز ثبت می‌شوند'}</span></div>
        {(() => {
          const rows = scorecardRows(card, p.levers);
          if (!rows.length) return <p className="muted">هنوز ابزاری استفاده یا سنجیده نشده است.</p>;
          return (
            <div className="table-wrap card">
              <table className="table-stack">
                <thead><tr><th scope="col">ابزار</th><th scope="col">قول ۳۰ روز</th><th scope="col">واقعاً آورد</th><th scope="col">دفعات</th><th scope="col">حکم</th></tr></thead>
                <tbody>
                  {rows.map((r) => (
                    <tr key={r.key}>
                      <td><Link href={r.href}>{r.label}</Link><div className="muted" style={{ fontSize: 13 }}>{r.basis}</div></td>
                      <td>{r.promised == null ? '—' : toman(r.promised)}{r.promisedToday && <span className="muted"> (قول امروز)</span>}</td>
                      <td>{r.realized == null ? '—' : toman(r.realized)}</td>
                      <td>{r.uses == null ? '—' : faInt(r.uses)}</td>
                      <td><span className={`badge ${r.verdict.tone === 'good' ? 'success' : r.verdict.tone === 'bad' ? 'danger' : r.verdict.tone === 'warn' ? 'warning' : 'neutral'}`}>{r.verdict.text}</span></td>
                    </tr>
                  ))}
                </tbody>
              </table>
            </div>
          );
        })()}
        <p className="muted" style={{ margin: 0 }} data-no-clamp>
          «قول» همان عددی است که برنامه هدف ۳۰ روز پیش برای هر ابزار حساب کرده بود (تا ۳۰ روز سابقه جمع شود، قول امروز). «واقعاً آورد»: برای کمپین‌ها و
          یادآوری‌ها سود اضافه در برابر گروه مقایسه؛ برای تماس، پیشنهاد سر صندوق، تغییر قیمت و هدیه، نتیجه دیده‌شده بدون گروه مقایسه (ممکن است بخشی بدون آن کار هم می‌آمد).
        </p>
      </section>}
      {tab === 'history' && owner && wins.length > 0 && <section aria-labelledby="wins-h" style={{ display: 'grid', gap: 12, marginBlockStart: 16 }}>
        <div className="section-head"><h2 id="wins-h" style={{ margin: 0 }}>کارنامه موفقیت برای اشتراک‌گذاری</h2></div>
        <p className="muted" style={{ margin: 0 }}>
          برای هدفی که رسید، یک صفحه عمومی کوتاه بسازید: دوره، درصد رسیدن و رشد نسبت به روند خودتان. هیچ مبلغی در آن نیست و نام فروشگاه فقط اگر بخواهید.
          هر وقت بخواهید برداشته می‌شود.
        </p>
        {wins.map((w) => (
          <article key={w.goal_id} className="card"><div className="card-body" style={{ display: 'grid', gap: 8 }}>
            <strong>{w.horizon === 1 ? jalaliName(w.start) : `${jalaliName(w.start)} تا ${jalaliName(w.end)}`}: {pct(w.achieved_pct)} هدف{w.growth_pct != null && <> · رشد اسمی {pct(w.growth_pct)} نسبت به روند</>}</strong>
            {w.card && !w.card.revoked ? (
              <>
                <p className="story-text" dir="ltr" style={{ textAlign: 'start', margin: 0 }}>{`${(process.env.APP_BASE_URL ?? '').replace(/\/$/, '')}/w/${w.card.code}`}</p>
                <form action={successCardAction} className="inline-form">
                  <input type="hidden" name="code" value={w.card.code} />
                  <input type="hidden" name="revoke" value="yes" />
                  <Link href={`/w/${w.card.code}`} className="btn">دیدن صفحه</Link>
                  <button type="submit" className="btn">برداشتن صفحه</button>
                  <span className="muted">{w.card.show_name ? 'با نام فروشگاه' : 'بدون نام فروشگاه'}</span>
                </form>
              </>
            ) : (
              <form action={successCardAction} className="inline-form">
                <input type="hidden" name="goal" value={w.goal_id} />
                <label className="inline-form"><input type="checkbox" name="show_name" value="yes" /> نام فروشگاه هم نوشته شود</label>
                <button type="submit" className="btn btn-primary">ساختن صفحه</button>
              </form>
            )}
          </div></article>
        ))}
      </section>}
      {tab === 'history' && <section aria-labelledby="hist-h" style={{ display: 'grid', gap: 12, marginBlockStart: 16 }}>
        <div className="section-head"><h2 id="hist-h" style={{ margin: 0 }}>کارنامه دوره‌های قبل ({HORIZON_FA[h]})</h2></div>
        {s.history.length === 0 ? <p className="muted">هنوز دوره گذشته‌ای با هدف ثبت‌شده نیست.</p> : (
          <ul className="card" style={{ listStyle: 'none', margin: 0, padding: 0 }}>
            {s.history.map((x) => {
              const hit = Number(x.actual) >= Number(x.target);
              return (
                <li key={x.month_start} className="card-body" style={{ borderBlockEnd: '1px solid var(--border)' }}>
                  <strong>{h === 1 ? jalaliName(x.month_start) : `${jalaliName(x.month_start)} تا ${jalaliName(x.month_end)}`}</strong>: هدف {toman(x.target)} · واقعی {toman(x.actual)}{' '}
                  <span className={`badge ${hit ? 'success' : 'warning'}`}>{hit ? 'رسید' : `${pct(x.achieved_pct)} هدف`}</span>
                  {x.growth_pct != null && <span className="muted"> · تغییر اسمی سود {pct(x.growth_pct)}</span>}
                </li>
              );
            })}
          </ul>
        )}
      </section>}
      </details>
    </main>
  );
}
