import type { PoolClient } from 'pg';
import type { WeekDrivers } from '@/lib/whyweek.mjs';
import { getActiveGoal } from '@/modules/goals';
import { diagnose } from '@/lib/coaching.mjs';
import { revenuePath } from '@/lib/revenue-path.mjs';
import { analyticsAsOf } from '@/lib/as-of';

export type Profile = {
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
  checks: { day: string; done: number; barrier: string; note: string }[];
};
export type Past = Plan & {
  review: { outcome: string; lesson: string; decision: string; result: Snapshot };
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
  const snapshot: Snapshot = {
    asOf,
    end: g.month_end,
    name: g.name,
    target: g.revenue.target,
    actual: g.revenue.actual,
    profit: g.profit_so_far,
    profitGoal: g.goal?.target ?? null,
    orders: w.week.orders,
    basket: w.week.orders ? w.week.revenue / w.week.orders : null,
    shortfall: revenuePath(g.revenue, g.days_elapsed, g.days_total)?.shortfall ?? null,
  };
  const stock = Math.max(0, ...g.proposal.levers.map((l) => l.out_now ?? 0));
  return { snapshot, diagnosis: diagnose(w, stock) };
}
