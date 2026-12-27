import { reserve, matureReview } from '../../lib/growth-outcome';
import { quality, refusal } from '../../lib/growth-quality';
import { actionBoard } from './board';
import type { Scenarios, Choice } from '@/lib/growth-board';
import { contextEvidence } from './contexts';
import { managerCycle, type Habit } from '@/lib/growth-cycle';
import { forecastForGoal } from './forecast-data';
import { arm } from '@/lib/growth-impact';
import { drivers, investigate, type Cause } from '@/lib/growth-causes';
import type { Experiment, Impact } from '@/lib/growth-impact';
import { diagnosticWeeks } from './diagnostic-data';
import { measureImpact } from './impact-data';
import { linkedOrders, type Linked } from './target-data';
import { activity, channels } from './target-data';
import {
  guardFor,
  closeDay,
  dailyPace,
  planDay,
  resources,
  type Work,
  type Pace,
  type Allocation,
} from '@/lib/growth-target';
import { memoryOf, interpret, type StoreMemory } from '@/lib/growth-memory';
import { constraints, parseLimits } from '@/lib/growth-dialog';
import type { Limits } from '@/lib/growth-target';
import { getGoalRestock } from '@/modules/goals/restock';
import { getDecisionInputs } from '@/modules/goals/decision-review';
import { model, acquisitionFirst, approach } from '../acquisition/adaptive.ts';
import { choosePortfolio } from '@/lib/goal-portfolio.mjs';
import type { Observation, PathGoal, ReflectionLog } from '@/lib/growth-review';
import { plusDays } from '@/lib/coaching.mjs';
import { countEvents, windowFacts, planCampaigns, type CampaignSignal } from './events';
import type { PoolClient } from 'pg';
import type { WeekDrivers } from '@/lib/whyweek.mjs';
import { getCustomerOverview } from '@/modules/customer-intelligence';
import { getCampaignLedger } from '@/modules/goals/contact-sales';
import { guidance, counters } from '@/lib/growth-guidance';
import { getActiveGoal, type GoalCosts, type GoalExecution, type GoalRecording } from '@/modules/goals';
import { diagnose } from '@/lib/coaching.mjs';
import { revenuePath } from '@/lib/revenue-path.mjs';
import { analyticsAsOf, businessToday } from '@/lib/as-of';

export type Profile = {
  zeroWeeks?: import('../../lib/growth-strategy').Reasons;
  scenarios?: { date: string; items: Scenarios };
  calendarLog?: { since: string; days: import('../../lib/growth-impact').ProofLog };
  contactFloor?: number;
  addonFloor?: number;
  flex?: number;
  minGain?: number;
  minuteValue?: number;
  memory?: StoreMemory;
  todayLimits?: { date: string; value: Limits };
  noteLimits?: { date?: string; value: Limits };
  dailyCash?: number;
  minMargin?: number;
  contactMinutes?: number;
  addonMinutes?: number;
  contactCost?: number;
  addonCost?: number;
  purchaseCash?: number;
  path?: PathGoal;
  previousPaths?: (PathGoal & { closed: string; lesson: string; final: number | null })[];
  sector?: string;
  minutes?: number;
  budget?: number;
  team?: number;
  vision?: string;
  constraint?: string;
  skills?: Record<string, number>;
};
export type Snapshot = {
  pace?: Pace;
  asOf: string;
  end: string;
  target: number | null;
  actual: number;
  profit: number;
  profitGoal: number | null;
  goods?: number;
  weeklyProfit?: number;
  newBuyers?: number;
  returning?: number;
  orders: number;
  basket: number | null;
  shortfall: number | null;
  name: string;
};
export type Plan = {
  groups?: Record<string, import('./cohorts').Group>;
  forecastRecord?: import('../../lib/growth-outcome').PromiseRecord;
  minuteValue?: number;
  portfolio?: Choice;
  practice?: { key: Habit; task: string };
  assignment?: Allocation;
  bundle?: Allocation[];
  progress?: number[];
  origin?: Cause;
  experiment?: Experiment;
  action: string;
  focus: string;
  target: number;
  unit: string;
  done: number;
  period: string;
  started: string;
  due: string;
  trigger: string;
  fallback: string;
  confidence: number;
  responsible: string;
  reality: string;
  expect: string;
  baseline: Snapshot;
  path?: PathGoal;
  initial?: Observation;
  test?: string;
  risk?: string;
  hypothesis?: string;
  disproof?: string;
  causes?: string[];
  metric?: string;
  threshold?: number;
  counter?: string;
  tactic?: string;
  since?: string;
  evidence?: string;
  events?: number;
  checks: {
    session?: ReflectionLog;
    automatic?: boolean;
    day: string;
    done: number;
    barrier: string;
    note: string;
  }[];
};
export type Past = Plan & {
  review: {
    practiceResult?: string;
    practiceProof?: string;
    nextPractice?: string;
    methodDays?: import('../../lib/growth-impact').ProofLog;
    decisions?: Partial<Record<Work, string>>;
    adhered?: boolean;
    impact?: Impact;
    linked?: Linked[];
    progress?: number[];
    revisedCause?: Cause;
    finalDay?: ReturnType<typeof closeDay>;
    campaign?: CampaignSignal;
    observation?: Observation;
    disrupted?: string;
    components?: import('../../lib/growth-components').Component[];
    resourceDays?: import('../../lib/growth-outcome').ResourceDay[];
    actualMinutes?: number;
    extraCost?: number;
    outcome: string;
    lesson: string;
    reflection?: string;
    events?: number;
    decision: string;
    result: Snapshot;
  };
  closed: string;
};
export type Question = { id: string; question: string; sent: string };
export type Journal = {
  outcomeHistory?: Past[];
  revision: number;
  profile: Profile;
  active: Plan | null;
  history: Past[];
  coaches: { id: string; name: string }[];
  requests: (Question & { name: string; reply: string | null; revoked: boolean })[];
};

export async function installed(db: PoolClient) {
  return (await db.query("SELECT to_regprocedure('public.growth_read(text)') IS NOT NULL AS ready")).rows[0]
    .ready;
}
export async function readJournal(
  db: PoolClient,
  brief = false,
  preferences = true,
): Promise<Journal | null> {
  if (!(await installed(db))) return null;
  const data = (await db.query('SELECT public.growth_read($1) data', [brief ? 'brief' : 'full'])).rows[0]
    .data;
  if (data.active?.experiment && data.active.since && data.profile?.calendarLog?.since === data.active.since)
    data.active.experiment.log = data.profile.calendarLog.days;
  if (data.active?.since && Object.hasOwn(counters, data.active.counter)) {
    const a = data.active;
    if (a.bundle?.length === 2) {
      a.progress = [];
      for (const row of a.bundle) a.progress.push(await countEvents(db, { ...a, counter: row.key }));
      a.events = a.bundle.reduce(
        (n: number, v: Allocation, i: number) => n + Math.min(v.count, a.progress[i]),
        0,
      );
    } else a.events = await countEvents(db, a);
    a.done = Math.min(a.target, a.events);
  }
  if (!brief && preferences) {
    const prefs = (
      await db.query(`SELECT (SELECT industry_key FROM public.business_profiles LIMIT 1) sector,
      (SELECT owner_minutes_per_day FROM public.analytics_settings LIMIT 1) minutes`)
    ).rows[0];
    data.profile = {
      sector: prefs.sector ?? 'general',
      minutes: prefs.minutes ?? undefined,
      ...data.profile,
    };
  }
  return { active: null, history: [], requests: [], coaches: [], ...data };
}
export async function coachInbox(db: PoolClient): Promise<Question[] | null> {
  if (!(await installed(db))) return null;
  return (await db.query("SELECT public.growth_read('inbox') data")).rows[0].data;
}
export async function evidence(db: PoolClient, notes?: Profile['zeroWeeks']) {
  const asOf = analyticsAsOf();
  const g = await getActiveGoal(db, asOf);
  const w: WeekDrivers = (await db.query('SELECT public.week_drivers($1::date) data', [asOf])).rows[0].data;
  // The goal's recent_week excludes today and may be truncated at the period boundary.
  // Align this review KPI with the seven inclusive dates of week_drivers instead.
  const goods = (
    await db.query<{ amount: number }>(
      `SELECT coalesce(sum(subtotal-discount_amount),0)::float8 amount
     FROM public.v_valid_invoices WHERE status='completed'
     AND purchased_at>=app.day_start($1::date-6) AND purchased_at<app.day_start($1::date+1)`,
      [asOf],
    )
  ).rows[0].amount;
  const daily = g.revenue.target || g.goal ? await activity(db, asOf) : null;
  const snapshot: Snapshot = {
    pace: daily ? (dailyPace(g, daily, await forecastForGoal(db, asOf, notes)) ?? undefined) : undefined,
    goods,
    asOf,
    end: g.month_end,
    name: g.name,
    target: g.revenue.target,
    actual: g.revenue.actual,
    profit: g.profit_so_far,
    profitGoal: g.goal?.target ?? null,
    weeklyProfit: w.week.net_profit,
    newBuyers: w.week.buyers ? w.week.new : undefined,
    returning: w.week.buyers ? w.week.returning : undefined,
    orders: w.week.orders,
    basket: w.week.orders ? w.week.revenue / w.week.orders : null,
    shortfall: revenuePath(g.revenue, g.days_elapsed, g.days_total)?.shortfall ?? null,
  };
  const stock = Math.max(0, ...g.proposal.levers.map((l) => l.out_now ?? 0));
  return { snapshot, diagnosis: diagnose(w, stock), w, g, daily };
}

export async function evidenceOfAction(
  db: PoolClient,
  a: Plan,
  cost?: number,
  disrupted = false,
  adhered = false,
) {
  const end = plusDays([businessToday(), analyticsAsOf()].sort()[0], -1);
  const impact = await measureImpact(db, a, end, cost, disrupted, adhered);
  const linked =
    a.since && ['contacts', 'addons'].includes(a.counter ?? '')
      ? (await linkedOrders(db, a.since, a.due)).filter((v) => a.bundle || a.counter === v.key)
      : undefined;
  return { impact, linked };
}
export async function dayResult(db: PoolClient, a: Plan) {
  const p = a.baseline.pace;
  if (
    !p ||
    !a.assignment ||
    p.date !== a.due ||
    !matureReview(a.due, businessToday()) ||
    !matureReview(a.due, analyticsAsOf())
  )
    return undefined;
  return closeDay(p, await activity(db, a.due), a.done, a.target);
}
export async function growthContext(db: PoolClient, j: Journal) {
  const { snapshot, diagnosis, w, g, daily } = await evidence(db, j.profile.zeroWeeks);
  const date = snapshot.asOf;
  const { recording, execution, costs } = (
    await db.query<{
      recording: GoalRecording | null;
      execution: GoalExecution | null;
      costs: GoalCosts | null;
    }>(
      `SELECT public.goal_recording($1::date) AS recording, public.goal_execution($1::date) AS execution,
      public.goal_costs($2::date, $3::date, $1::date) AS costs`,
      [date, g.month_start, g.month_end],
    )
  ).rows[0];
  const overview = await getCustomerOverview(db, date, null, false);
  const customers = {
    total: overview.total,
    risk: overview.segments.find((v) => v.segment === 'At Risk')?.customers ?? 0,
    opportunity: overview.segments.find((v) => v.segment === 'Opportunity')?.customers ?? 0,
    date: overview.source.kind === 'snapshot' ? overview.source.asOf : date,
  };
  const ledger = await getCampaignLedger(db, g.month_start, date);
  const campaigns = {
    measured: ledger.filter((v) => v.outcome === 'positive' || v.outcome === 'not_positive').length,
    negative: ledger.filter((v) => v.outcome === 'not_positive').length,
  };
  const signals = (
    await db.query(
      `SELECT
 count(*) FILTER(WHERE feature='competitors')::int competitors,
 count(*) FILTER(WHERE feature IN ('pricing','product_pnl'))::int prices,
 count(*) FILTER(WHERE feature='credit')::int credit,
 (SELECT count(*)::int FROM public.product_reorder_points r JOIN public.products p ON p.seller_id=r.seller_id AND p.id=r.product_id
 WHERE p.is_active AND r.order_qty>0 AND r.as_of BETWEEN $1::date-6 AND $1::date) restock,
 (SELECT count(*)::int FROM public.call_list($1::date,5)) calls
 FROM public.insights WHERE status='open' AND last_seen BETWEEN $1::date-6 AND $1::date`,
      [date],
    )
  ).rows[0];
  const finalDay = j.active ? await dayResult(db, j.active) : undefined;
  const campaignsInPlan = j.active ? await planCampaigns(db, j.active, date) : [];
  const assessment = j.active ? await reviewWindow(db, j.active) : undefined;
  const guide = guidance(
    snapshot,
    { w, proposal: g.proposal, recording, execution, costs, customers, signals, campaigns },
    j,
  );
  const weeks = await diagnosticWeeks(db, date);
  const roots = investigate(weeks, !g.proposal.new_store && recording?.complete !== false);
  const proof = j.active ? await evidenceOfAction(db, j.active) : undefined;
  const lead = roots[0];
  if (
    lead?.strength >= 2 &&
    guide.plan.choice !== 'records' &&
    !(costs && costs.source !== 'none' && costs.after < 0) &&
    j.history[0]?.review.decision !== 'stop'
  ) {
    guide.plan.choice = lead.focus;
    guide.reason = lead.title + ' · ' + lead.support + ' ' + lead.test;
  }
  const pace = snapshot.pace;
  const learned = interpret(memoryOf(j), date, j.profile);
  const { blocked, caps, preferred, caution } = learned;
  const adaptive = await model(db, date);
  const individual = acquisitionFirst(adaptive);
  if (individual && !blocked.includes('contacts')) blocked.push('contacts');
  if (individual && !j.active && guide.plan.choice === 'orders') {
    guide.plan.choice = 'market';
    guide.reason = approach(adaptive);
  }
  const report = quality(j, date);
  for (const k of ['contacts', 'addons'] as Work[]) {
    if (report.pause.has(k) && !blocked.includes(k)) blocked.push(k);
    if (report.limited.has(k)) caps[k] = 1;
  }
  const reserved = reserve(j, date);
  const limits = {
    ...resources(j.profile, constraints(j.profile, date)),
    reserved,
    noBundle: report.limited.has('bundle'),
    caps,
    preferred,
    caution,
  };
  const guard = daily
    ? guardFor(
        daily,
        recording?.complete !== false,
        !!costs && costs.source !== 'none' && costs.after < 0,
        !!g.proposal.new_store,
      )
    : '';
  const options = pace && !guard ? await channels(db, date) : [];
  for (const item of options) if (item.key === 'contacts') item.available = signals.calls;
  const primary = guide.plan.choice;
  const protectedFocus = primary === 'records';
  const scheduled = j.active?.experiment;
  const trialGuard =
    scheduled && date >= scheduled.start && date <= plusDays(scheduled.start, 27)
      ? 'روز مقایسه · ' +
        arm(scheduled, date) +
        ' · برای جلوگیری از تداخل، پیشنهاد اضافه متوقف است. فقط تقویم توافق‌شده را دنبال کن.'
      : '';
  const day = pace
    ? planDay(
        pace,
        options,
        limits,
        guard ||
          trialGuard ||
          (j.profile.noteLimits &&
          j.profile.constraint &&
          (!j.profile.noteLimits.date || j.profile.noteLimits.date === date)
            ? parseLimits(j.profile.constraint).question
            : '') ||
          lead?.hold ||
          (protectedFocus ? 'ابتدا این مورد را بررسی کن. ' + guide.reason : ''),
        primary,
        blocked,
      )
    : null;
  // A low-evidence free trial may not displace a diagnosed stock or margin issue.
  if (day?.lines[0]?.trial && lead?.strength >= 2 && lead.focus !== day.focus) {
    day.used -= day.lines.reduce((n, x) => n + x.minutes, 0);
    day.spent -= day.lines.reduce((n, x) => n + x.cost, 0);
    day.lines = [];
    day.focus = primary;
    day.why = 'اول ' + lead.title + ' را بررسی کن. ' + lead.test;
  }
  if (day?.lines.length) {
    guide.plan.choice = day.focus;
    guide.reason =
      day.why + ' ' + (lead?.strength >= 2 ? lead.title + ' · ' + lead.support : guide.findings[0].value);
    if (lead?.strength >= 2 && lead.focus !== day.focus)
      day.notes.unshift('قبل از اجرا، ' + lead.title + ' را بررسی کن. ' + lead.test);
  }
  const manager = managerCycle(j, j.active?.focus ?? guide.plan.choice, date);
  if (manager.smaller) guide.plan.limit = 1;
  guide.steps = (limits.smsOnly ? [] : guide.steps)
    .filter(
      (t) =>
        !(
          (t.focus === 'orders' &&
            (limits.unavailable?.includes('contacts') || blocked.includes('contacts'))) ||
          (t.focus === 'basket' && (limits.unavailable?.includes('addons') || blocked.includes('addons')))
        ),
    )
    .map((t) => ({ ...t, fits: t.minutes <= limits.minutes }))
    .sort(
      (a, b) =>
        Number(b.fits) - Number(a.fits) ||
        Number(b.focus === guide.plan.choice) - Number(a.focus === guide.plan.choice),
    );
  let alternatives = null;
  if (
    day &&
    !j.active &&
    !day.guard &&
    !pace?.uncertain &&
    pace?.sales &&
    pace.sales.gap > 0 &&
    date === businessToday()
  ) {
    const budget = Math.max(0, limits.budget - day.spent);
    const minutes = Math.max(0, limits.minutes - day.used);
    const gap = pace.sales.gap;
    const inputs = await getDecisionInputs(db, gap, budget, limits.minMargin);
    const selection =
      inputs.messagingEnabled &&
      !refusal(report, { key: 'sms', title: '' }) &&
      !limits.noSms &&
      (limits.smsOnly || !limits.unavailable?.includes('contacts')) &&
      pace.days >= 7 &&
      gap > 0 &&
      minutes >= 2
        ? choosePortfolio(inputs.offers, {
            gap,
            capacity: Math.floor(minutes / 2),
            budget: inputs.budget,
            minMargin: limits.minMargin,
          })
        : null;
    const purchase =
      limits.smsOnly || minutes < 10 || refusal(report, { key: 'buy', title: '' })
        ? 0
        : Math.max(0, (j.profile.purchaseCash ?? 0) - reserved.capital);
    const stock = purchase > 0 ? await getGoalRestock(db, date, purchase, gap, pace.days - 1) : null;
    alternatives = {
      minutes,
      budget,
      purchase,
      enabled: inputs.messagingEnabled,
      messages:
        selection?.ids.length && selection.profit > selection.ids.length * 2 * limits.minuteValue
          ? {
              count: selection.ids.length,
              profit: selection.profit - selection.ids.length * 2 * limits.minuteValue,
              cost: selection.cost,
              revenue: selection.revenue,
            }
          : null,
      stock: stock?.basket && stock.basket.downside.gross > limits.minuteValue * 10 ? stock.basket : null,
      href:
        '/goal/decisions?h=' +
        pace.horizon +
        '&minutes=' +
        minutes +
        '&cash=' +
        budget +
        '&margin=' +
        limits.minMargin +
        '&purchase=' +
        purchase,
    };
  }
  const board = await actionBoard(db, j, day, blocked);
  const primaryRow = board?.best.rows[0];
  if (primaryRow && primaryRow.key !== 'daily') {
    guide.plan.choice = primaryRow.focus;
    guide.reason = 'اولویت مقایسه هفتگی · ' + primaryRow.title + '، مشروط به کنترل مفروضات و تأیید مدیر.';
    guide.steps.sort((a, b) => Number(b.focus === primaryRow.focus) - Number(a.focus === primaryRow.focus));
  }
  if (individual && !j.active && guide.plan.choice === 'orders') {
    guide.plan.choice = 'market';
    guide.reason = approach(adaptive);
  }
  return {
    adaptive,
    activeGoal: g,
    board,
    finalDay,
    manager: primaryRow ? managerCycle(j, j.active?.focus ?? guide.plan.choice, date) : manager,
    learned,
    roots,
    drivers: drivers(weeks),
    segments: await contextEvidence(db, date),
    proof,
    campaignsInPlan,
    assessment,
    day,
    alternatives,
    options,
    blocked,
    pathCurrent: j.profile.path
      ? await observation(db, j.profile.path.metric, j.profile.path.due)
      : undefined,
    snapshot,
    diagnosis,
    ...guide,
  };
}

export async function observation(db: PoolClient, metric: string, cutoff: string): Promise<Observation> {
  const asOf = [cutoff, analyticsAsOf(), plusDays(businessToday(), -1)].sort()[0];
  const facts = await windowFacts(db, asOf);
  const value = facts[metric as keyof typeof facts];
  const amount = typeof value === 'number' ? Math.round(value) : null;
  const reason = !facts.orders
    ? 'در این هفته فاکتور معتبر نداریم.'
    : !facts.history
      ? 'سابقه قبل از هفته برای مقایسه کم است.'
      : !facts.recorded
        ? 'ثبت فروش یا صندوق نیاز به بررسی دارد.'
        : !facts.completeCosts
          ? 'بهای خرید کامل نیست و نمی‌توان تغییر سود را سنجید.'
          : (metric === 'returning' || metric === 'newBuyers') && !facts.identified
            ? 'بخشی از فاکتورها بدون مشتری مشخص هستند.'
            : '';
  return {
    asOf,
    amount,
    sales: facts.goods,
    profit: facts.completeCosts ? facts.weeklyProfit : null,
    reliable: !reason && amount != null,
    reason,
  };
}

// Keep the accepted baseline immutable. A backdated sale, return or corrected cost
// can change the reference week even when the close date is pinned.
export async function reviewWindow(db: PoolClient, plan: Plan): Promise<Observation | undefined> {
  const { metric, initial } = plan;
  if (!metric || !initial) return;
  const end = await observation(db, metric, plan.due);
  if (!initial.reliable || initial.asOf !== plusDays(plan.started, -1) || end.asOf <= initial.asOf)
    return end;
  const verified = await observation(db, metric, initial.asOf);
  if (
    verified.amount !== initial.amount ||
    (initial.sales != null && verified.sales !== initial.sales) ||
    verified.profit !== initial.profit ||
    !verified.reliable ||
    verified.asOf !== initial.asOf
  ) {
    return {
      ...end,
      reliable: false,
      reason: 'ارقام یا کیفیت ثبت هفته شروع تغییر کرده است.',
      revisedStart: { amount: verified.amount, profit: verified.profit },
    };
  }
  return end;
}
