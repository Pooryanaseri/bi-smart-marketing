import type { Observation, PathGoal, ReflectionLog } from '@/lib/growth-review';
import { plusDays } from '@/lib/coaching.mjs';
import { countEvents, windowFacts, planCampaigns, type CampaignSignal } from './events';
import type { PoolClient } from 'pg';
import type { WeekDrivers } from '@/lib/whyweek.mjs';
import { getCustomerOverview } from '@/modules/customer-intelligence';
import { getCampaignLedger } from '@/modules/goals/contact-sales';
import { guidance, counters } from '@/lib/growth-guidance';
import { getActiveGoal, getGoalCosts, getGoalExecution, getGoalRecording } from '@/modules/goals';
import { diagnose } from '@/lib/coaching.mjs';
import { revenuePath } from '@/lib/revenue-path.mjs';
import { analyticsAsOf, businessToday } from '@/lib/as-of';

export type Profile = {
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
    campaign?: CampaignSignal;
    observation?: Observation;
    disrupted?: string;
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
  revision: number;
  profile: Profile;
  active: Plan | null;
  history: Past[];
  coaches: { id: string; name: string }[];
  requests: (Question & { name: string; reply: string | null; revoked: boolean })[];
};

export async function installed(db: PoolClient) {
  return (await db.query("SELECT to_regprocedure('public.growth_read(text)') IS NOT NULL AS ready")).rows[0].ready;
}
export async function readJournal(db: PoolClient, brief = false): Promise<Journal | null> {
  if (!(await installed(db))) return null;
  const data = (await db.query('SELECT public.growth_read($1) data', [brief ? 'brief' : 'full'])).rows[0].data;
  if (data.active?.since && Object.hasOwn(counters, data.active.counter)) {
    const a = data.active;
    a.events = await countEvents(db, a);
    a.done = Math.min(a.target, a.events);
  }
  if (!brief) {
    const prefs = (
      await db.query(`SELECT (SELECT industry_key FROM public.business_profiles LIMIT 1) sector,
      (SELECT owner_minutes_per_day FROM public.analytics_settings LIMIT 1) minutes`)
    ).rows[0];
    data.profile = { sector: prefs.sector ?? 'general', minutes: prefs.minutes ?? undefined, ...data.profile };
  }
  return { active: null, history: [], requests: [], coaches: [], ...data };
}
export async function coachInbox(db: PoolClient): Promise<Question[] | null> {
  if (!(await installed(db))) return null;
  return (await db.query("SELECT public.growth_read('inbox') data")).rows[0].data;
}
export async function evidence(db: PoolClient) {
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
  const snapshot: Snapshot = {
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
  return { snapshot, diagnosis: diagnose(w, stock), w, g };
}

export async function growthContext(db: PoolClient, j: Journal) {
  const { snapshot, diagnosis, w, g } = await evidence(db);
  const date = snapshot.asOf;
  const recording = await getGoalRecording(db, date);
  const execution = await getGoalExecution(db, date);
  const costs = await getGoalCosts(db, g.month_start, g.month_end, date);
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
  const campaignsInPlan = j.active ? await planCampaigns(db, j.active, date) : [];
  const assessment = j.active ? await reviewWindow(db, j.active) : undefined;
  return {
    campaignsInPlan,
    assessment,
    pathCurrent: j.profile.path ? await observation(db, j.profile.path.metric, j.profile.path.due) : undefined,
    snapshot,
    diagnosis,
    ...guidance(
      snapshot,
      { w, proposal: g.proposal, recording, execution, costs, customers, signals, campaigns },
      j,
    ),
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
  if (!initial.reliable || initial.asOf !== plusDays(plan.started, -1) || end.asOf <= initial.asOf) return end;
  const verified = await observation(db, metric, initial.asOf);
  if (
    verified.amount !== initial.amount ||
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
