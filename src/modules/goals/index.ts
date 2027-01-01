import { weekdaySchedule } from '@/lib/revenue-path.mjs';
import type { CallResults } from '@/modules/calls';
import type { PoolClient } from 'pg';
import { horizonFacts } from '@/lib/goal-realism.mjs';
import { isoToJalali } from '@/lib/jalali.mjs';
import { HORIZONS, MONTHS_FA } from '@/lib/goal.mjs';
import { jalaliMonthRange } from '@/modules/acquisition';

/**
 * «هدف سود» (migrations 0140, 0141): net-profit goals for this Jalali month and the next 3, 6 and 12 months, each
 * proposed from the store's own numbers (run rate x season + what every tool of the app can add, with its basis),
 * set by the owner, and tracked day by day in % of the goal and % of growth. The arithmetic is in SQL.
 */
export interface GoalLever {
  key: string; monthly: number; once?: number; basis: 'measured' | 'observed' | 'estimated' | 'assumed' | 'none'; people?: number;
  rate?: number | null; per_person?: number | null; per_buyer?: number; per_order?: number; treated?: number; products?: number;
  share?: number; acceptance?: number; unit_profit?: number; avg_cart?: number; kinds?: { kind: string; year: number; treated: number }[];
  // 0170: pre-orders, bundles, wholesale
  units?: number; items?: number; margin?: number; proposed?: number; live?: number; uplift_pp?: number;
  buyers?: number; orders?: number; hand_discount?: number; tier_pct?: number; tiers_set?: boolean;
  // 0171: profit leaks; the price tool's products with competitor prices
  with_competitors?: number;
  // 0174: learned rates; 0176: what the goal counts
  weight?: number; unused?: boolean; counted_monthly?: number; counted_once?: number;
  judged?: number; picked_up?: number;
  stale_products?: number; stale_amount?: number; below_cost?: number; discount_members?: number; discount_amount?: number; discount_net?: number;
  // 0196: «خرید ارزان‌تر»: the monthly gap before the half assumed
  gap?: number;
  // 0197: sales lost to empty shelves
  lost_90?: number; out_now?: number;
}
export interface GoalProposal {
  as_of: string; start: string; end: string; days: number; horizon_months: number; run_rate: number; season_index: number;
  season_basis: 'last_year' | 'flat'; baseline: number; months: { from: string; to: string; net_profit: number }[]; orders_90: number;
  profit_90: number; per_order: number; last_year: number | null; levers: GoalLever[]; levers_total: number; monthly_total: number; potential_total?: number;
  counted_monthly_total?: number; counted_once_total?: number;
  /** 0189: the committed goal the app stands behind, how often the store's past periods reached it, the plan's coverage */
  margin_pct?: number; committed?: number | null; committed_reach?: { reached: number | null; of: number }; coverage?: { tools: number; gap: number | null; ratio: number | null };
  /** 0196: a young store (under 90 days of sales): its own days of history and how far under its trend the committed goal is */
  history_days?: number; new_store?: boolean; new_store_pct?: number;
  once_total: number; cap: number | null; extra: number; proposed: number | null; growth_pct: number | null;
  growth_vs_last_year_pct: number | null; dead_stock: { products: number; cash: number };
}
export type Choice = {version:string; horizon:number; start:string; end:string};
export async function goalChoice(db:PoolClient):Promise<Choice|null|undefined>{
 if (!(await db.query("select to_regprocedure('public.coaching_goal()') is not null ok")).rows[0].ok) return undefined;
 return (await db.query('select public.coaching_goal() pick')).rows[0].pick;
}
export interface GoalStatus {
  choiceVersion?: string;
  revenue: { weights?: number[] | null; available: boolean; target: number | null; actual: number; recent_week: number | null; preceding_week: number | null; covered: number | null; collected: number | null };
  horizon: number; month_start: string; month_end: string; name: string; as_of: string;
  goal: { target: number; baseline: number; proposed: number | null; set_at: string; evidence: GoalProposal; growth_pct: number | null } | null;
  profit_so_far: number; profit_today: number; days_total: number; days_elapsed: number; days_left: number;
  pace: number | null; projection: number; state: 'none' | 'behind' | 'ahead' | 'reached'; remaining: number | null;
  per_day_needed: number | null; time_pct: number; achieved_pct: number | null; projected_pct: number | null;
  growth_so_far_pct: number | null; last_year_so_far: number | null; vs_last_year_pct: number | null; proposal: GoalProposal;
  history: { month_start: string; month_end: string; target: number; baseline: number; actual: number; achieved_pct: number | null; growth_pct: number | null }[];
}

const faYear = (y: number) => new Intl.NumberFormat('fa-IR', { useGrouping: false }).format(y);
export const jalaliName = (iso: string) => { const { jy, jm } = isoToJalali(iso); return `${MONTHS_FA[jm - 1]} ${faYear(jy)}`; };

/** The period of a horizon: from the start of the Jalali month containing asOf, h whole months. */
export function goalPeriod(asOf: string, horizon: number) {
  const { jy, jm } = isoToJalali(asOf);
  const last = jm + horizon - 1;
  const ly = jy + Math.floor((last - 1) / 12), lm = ((last - 1) % 12) + 1;
  const start = jalaliMonthRange(jy, jm).start, end = jalaliMonthRange(ly, lm).end;
  const name = horizon === 1 ? jalaliName(asOf) : `${MONTHS_FA[jm - 1]}${jy !== ly ? ` ${faYear(jy)}` : ''} تا ${MONTHS_FA[lm - 1]} ${faYear(ly)}`;
  return { horizon, start, end, name };
}

/** A period's name from its own dates («آبان تا دی ۱۴۰۵»). */
function periodName(start: string, end: string) {
  const a = isoToJalali(start), b = isoToJalali(end);
  return `${MONTHS_FA[a.jm - 1]}${a.jy !== b.jy ? ` ${faYear(a.jy)}` : ''} تا ${MONTHS_FA[b.jm - 1]} ${faYear(b.jy)}`;
}

/**
 * The period of a horizon today: the goal already set for it that runs through asOf (a 3-month goal set in Aban is
 * still Aban-Dey in Azar), else a new one from this month.
 */
async function hasRevenueGoals(db: PoolClient): Promise<boolean> {
  return (await db.query("SELECT to_regclass('public.revenue_goals') IS NOT NULL AS available")).rows[0].available;
}

function goalPeriodsSource(available: boolean) {
  const columns = 'horizon_months, month_start, month_end, updated_at';
  return available
    ? `(SELECT ${columns} FROM public.profit_goals UNION ALL SELECT ${columns} FROM public.revenue_goals) goals`
    : 'public.profit_goals';
}

async function periodFor(db: PoolClient, asOf: string, horizon: number, available: boolean) {
  const r = (await db.query(`SELECT month_start::text AS start, month_end::text AS end FROM ${goalPeriodsSource(available)}
    WHERE horizon_months = $1 AND $2::date BETWEEN month_start AND month_end ORDER BY month_start DESC LIMIT 1`, [horizon, asOf])).rows[0];
  return r ? { horizon, start: r.start as string, end: r.end as string, name: periodName(r.start, r.end) } : goalPeriod(asOf, horizon);
}

/** Small frame summary. Read one active period without building its proposal or its history. */
export async function activeAnalysisSummary(db: PoolClient, asOf: string) {
  const available = await hasRevenueGoals(db);
  const periods = goalPeriodsSource(available);
  const pick = await goalChoice(db);
  const { rows } = await db.query<{horizon:number; revenueLeft:number|null; profitLeft:number|null}>(`
    WITH active AS (
      SELECT horizon_months, month_start, updated_at FROM ${periods}
      WHERE horizon_months IN (3,6,12) AND $1::date BETWEEN month_start AND month_end
    ), period AS (
      SELECT horizon_months, max(month_start) AS month_start FROM active
      GROUP BY horizon_months ORDER BY (horizon_months=$2 AND max(month_start)=$3::date) DESC NULLS LAST, max(updated_at) DESC, horizon_months LIMIT 1
    )
    SELECT g.horizon_months AS horizon,
      ${available ? 'CASE WHEN r.target IS NOT NULL THEN greatest(0,r.target-a.sales)::float8 END' : 'NULL::float8'} AS "revenueLeft",
      CASE WHEN p.target_profit IS NOT NULL THEN greatest(0,p.target_profit-a.profit)::float8 END AS "profitLeft"
    FROM period g LEFT JOIN public.profit_goals p USING (horizon_months,month_start)
    ${available ? 'LEFT JOIN public.revenue_goals r USING (horizon_months,month_start)' : ''}
    CROSS JOIN LATERAL (
      SELECT coalesce(sum(subtotal-discount_amount),0) AS sales, coalesce(sum(net_profit),0) AS profit
      FROM public.v_valid_invoices WHERE status='completed' AND purchased_at>=app.day_start(g.month_start)
        AND purchased_at<app.day_start($1::date+1)
    ) a`, [asOf,pick?.horizon??null,pick?.start??null]);
  return rows[0] ?? null;
}

/** Navigation only shows attainment. Proposals, collections and history belong to the selected period. */
export async function getGoalNavigation(db: PoolClient, asOf: string, selected: GoalStatus) {
  const available = selected.revenue.available;
  const { rows } = await db.query<{ horizon: number; revenuePct: number | null; profitPct: number | null }>(`
    WITH active AS (
      SELECT DISTINCT ON (horizon_months) horizon_months, month_start
      FROM ${goalPeriodsSource(available)}
      WHERE horizon_months = ANY($2::int[]) AND $1::date BETWEEN month_start AND month_end
      ORDER BY horizon_months, month_start DESC
    )
    SELECT g.horizon_months AS horizon,
      ${available ? '100 * a.revenue::float8 / nullif(r.target::float8,0)' : 'NULL::float8'} AS "revenuePct",
      round(a.profit / nullif(p.target_profit,0) * 100, 1)::float8 AS "profitPct"
    FROM active g LEFT JOIN public.profit_goals p USING (horizon_months, month_start)
    ${available ? 'LEFT JOIN public.revenue_goals r USING (horizon_months, month_start)' : ''}
    CROSS JOIN LATERAL (
      SELECT coalesce(sum(subtotal - discount_amount),0) AS revenue, coalesce(sum(net_profit),0) AS profit
      FROM public.v_valid_invoices WHERE status='completed' AND purchased_at >= app.day_start(g.month_start)
        AND purchased_at < app.day_start($1::date + 1)
    ) a`, [asOf, HORIZONS.filter((h) => h !== selected.horizon)]);
  return HORIZONS.map((horizon) => horizon === selected.horizon
    ? { horizon, revenuePct: selected.revenue.target ? 100 * selected.revenue.actual / selected.revenue.target : null, profitPct: selected.achieved_pct }
    : rows.find((row) => row.horizon === horizon) ?? { horizon, revenuePct: null, profitPct: null });
}

/** The horizons at once (the levers are computed once): 3, 6 and 12 months; a goal is never a single month. */
export async function getGoalPlan(db: PoolClient, asOf: string, horizons: number[] = HORIZONS): Promise<GoalStatus[]> {
  return readGoalPlan(db, asOf, horizons, await hasRevenueGoals(db));
}

async function readGoalPlan(db: PoolClient, asOf: string, horizons: number[], available: boolean): Promise<GoalStatus[]> {
  const periods: { horizon: number; start: string; end: string; name: string }[] = [];
  for (const h of horizons) periods.push(await periodFor(db, asOf, h, available));
  const r = (await db.query('SELECT public.goal_plan($1::date, $2::jsonb) AS r', [asOf, JSON.stringify(periods.map((p) => ({ horizon: p.horizon, start: p.start, end: p.end })))])).rows[0].r;
  const results: GoalStatus[] = [];
  for (const [i, status] of (r.periods as GoalStatus[]).entries()) {
    const p = periods[i];
    const revenue = (await db.query<Omit<GoalStatus['revenue'], 'available'>>(`
      WITH sales AS (
        SELECT i.purchased_at, i.subtotal - i.discount_amount AS total_amount, EXISTS (SELECT 1 FROM public.invoice_items it WHERE it.invoice_id=i.id)
          AND NOT EXISTS (SELECT 1 FROM public.invoice_items it WHERE it.invoice_id=i.id AND it.cost_price <= 0) AS costed
        FROM public.v_valid_invoices i WHERE i.status='completed'
          AND i.purchased_at >= app.day_start($1::date) AND i.purchased_at < app.day_start($2::date + 1)
      )
      SELECT coalesce(sum(total_amount),0)::float8 AS actual,
        (sum(total_amount) FILTER (WHERE purchased_at >= (SELECT app.day_start($2::date - 7))
          AND purchased_at < (SELECT app.day_start($2::date))))::float8 AS recent_week,
        (sum(total_amount) FILTER (WHERE purchased_at >= (SELECT app.day_start($2::date - 14))
          AND purchased_at < (SELECT app.day_start($2::date - 7))))::float8 AS preceding_week,
        (100 * coalesce(sum(total_amount) FILTER (WHERE costed),0) / nullif(sum(total_amount),0))::float8 AS covered,
        ${available ? '(SELECT target::float8 FROM public.revenue_goals WHERE horizon_months=$3 AND month_start=$1::date)' : 'NULL::float8'} AS target,
        (SELECT sum(l.debit-l.credit)::float8 FROM public.acc_entries e
           LEFT JOIN public.acc_entries original ON original.id=e.reverses_id
           JOIN public.acc_lines l ON l.entry_id=e.id JOIN public.acc_accounts a ON a.id=l.account_id
           WHERE e.entry_date BETWEEN $1::date AND $2::date AND a.kind IN ('cash','bank','pos')
             AND coalesce(original.kind,e.kind) IN ('sale','receipt')) AS collected
      FROM sales`, available ? [p.start, asOf, p.horizon] : [p.start, asOf])).rows[0];
    if (revenue.target != null) {
      const {rows} = await db.query<{offset_day:number; amount:number}>(`
        SELECT (purchased_at AT TIME ZONE app.business_tz())::date - ($1::date - 84) AS offset_day,
          sum(subtotal-discount_amount)::float8 AS amount FROM public.v_valid_invoices
        WHERE status='completed' AND purchased_at >= app.day_start($1::date - 84)
          AND purchased_at < app.day_start($1::date) GROUP BY 1`, [p.start]);
      const days = Array<number>(84).fill(0);
      for (const row of rows) days[row.offset_day] = row.amount;
      revenue.weights = weekdaySchedule(days);
    }
    results.push({ ...status, name: p.name, revenue: { ...revenue, available } });
  }
  return results;
}

export async function setRevenueGoal(db: PoolClient, asOf: string, horizon: number, target: number) {
  if (!(await hasRevenueGoals(db))) throw new Error('ثبت هدف درآمد پس از به‌روزرسانی پایگاه داده فعال می‌شود.');
  const p = await periodFor(db, asOf, horizon, true);
  await db.query(`INSERT INTO public.revenue_goals (horizon_months, month_start, month_end, target)
    VALUES ($1,$2,$3,$4) ON CONFLICT (seller_id,horizon_months,month_start)
    DO UPDATE SET target=excluded.target, updated_at=now()`, [horizon, p.start, p.end, target]);
}

/** Owner: the goal of a horizon (the proposal is recomputed on the server and kept as evidence). */
export async function setProfitGoal(db: PoolClient, asOf: string, horizon: number, target: number) {
  const p = await periodFor(db, asOf, horizon, await hasRevenueGoals(db));
  return (await db.query('SELECT public.set_profit_goal($1, $2::date, $3::date, $4::date, $5) AS r', [horizon, p.start, p.end, asOf, target])).rows[0].r as {
    horizon: number; target: number; baseline: number; proposed: number | null; growth_pct: number | null; too_high: boolean };
}

/**
 * The store's net profit in 30-day buckets up to asOf (oldest first), only whole buckets after its first sale: the
 * history lib/goal-realism.mjs measures periods and the owner's figure against. Valid invoices only (GR-08, the view).
 */
export async function getGoalHistory(db: PoolClient, asOf: string, buckets = 39): Promise<{ buckets: number[]; first_sale: string | null }> {
  const r = (await db.query(`
    WITH f AS (SELECT min(purchased_at) AS first FROM public.v_valid_invoices WHERE status = 'completed'),
    b AS (
      SELECT k, $1::date - (k + 1) * 30 + 1 AS d_from FROM generate_series(0, $2::int - 1) k
    ), totals AS (
      SELECT (($1::date - (i.purchased_at AT TIME ZONE app.business_tz())::date) / 30) AS k,
        sum(i.net_profit) AS profit
      FROM public.v_valid_invoices i WHERE i.status = 'completed'
        AND i.purchased_at >= app.day_start($1::date - $2::int * 30 + 1)
        AND i.purchased_at < app.day_start($1::date + 1)
      GROUP BY 1
    )
    SELECT (SELECT first FROM f)::date::text AS first_sale,
      coalesce(jsonb_agg(coalesce(t.profit, 0) ORDER BY b.k DESC)
        FILTER (WHERE app.day_start(b.d_from) >= (SELECT first FROM f) - interval '1 day'), '[]') AS buckets
    FROM b LEFT JOIN totals t USING (k)`, [asOf, buckets])).rows[0];
  return { first_sale: r.first_sale, buckets: (r.buckets as (string | number)[]).map(Number) };
}

/** The last 30 days' actions for «اثر کارها روی هدف» (lib/effects.mjs): measured kinds and personal messages. */
export async function getActionEffects(db: PoolClient, labels: Record<string, string>, c: CallResults) {
  const kinds = (await db.query(`SELECT kind, measured, coalesce(incremental_net_profit, 0)::float8 AS profit
      FROM public.action_scoreboard(30) WHERE measured > 0`)).rows.map((r) => ({
    kind: r.kind as string, measured: Number(r.measured), profit: Number(r.profit),
    label: labels[r.kind] ?? (String(r.kind).startsWith('manual_') ? 'کمپین دستی' : String(r.kind)) }));
  return { kinds, messages: { count: Number(c.messages) + Number(c.calls), buyers: Number(c.buyers), net_profit: Number(c.net_profit) } };
}

/**
 * Today's need for the month's goal, cheaply (the sale page, opened all day): the goal, the month's net profit before
 * today (valid invoices only, GR-08), and what is left per day, today included. Null without a month goal.
 */
export async function getTodayNeed(db: PoolClient, asOf: string): Promise<{ target: number; before: number; daysLeft: number; need: number } | null> {
  const pick=await goalChoice(db);
  const r = (await db.query(`SELECT g.target_profit::float8 AS target, g.month_end::text AS end,
      coalesce((SELECT sum(i.net_profit) FROM public.v_valid_invoices i WHERE i.status = 'completed'
        AND i.purchased_at >= app.day_start(g.month_start) AND i.purchased_at < app.day_start($1::date)), 0)::float8 AS before
    FROM public.profit_goals g WHERE g.horizon_months IN (3, 6, 12) AND $1::date BETWEEN g.month_start AND g.month_end
    AND ($2::int IS NULL OR (g.horizon_months=$2 AND g.month_start=$3::date))
    ORDER BY g.updated_at DESC LIMIT 1`, [asOf,pick&&pick.start<=asOf&&asOf<=pick.end?pick.horizon:null,pick?.start??null])).rows[0];
  if (!r) return null;
  const daysLeft = Math.round((Date.parse(r.end) - Date.parse(asOf)) / 86_400_000) + 1;
  return { target: r.target, before: r.before, daysLeft, need: Math.max(0, (r.target - r.before) / Math.max(1, daysLeft)) };
}

/**
 * The goal the store works toward: the explicit owner selection, falling back to the one set most recently among 3, 6 and 12 months that runs through asOf; without
 * one, the horizon the store's history can carry (`fallback`, lib/goal-realism.mjs), with its proposal.
 */
export async function getActiveGoal(db: PoolClient, asOf: string, fallback?: number): Promise<GoalStatus> {
  const available = await hasRevenueGoals(db);
  const pick = await goalChoice(db);
  const h = await activeHorizon(db, asOf, fallback, available,pick??null);
  const goal = (await readGoalPlan(db, asOf, [h], available))[0];
  if(pick && pick.horizon===h && pick.start===goal.month_start) goal.choiceVersion=pick.version;
  return goal;
}

export async function activeHorizon(db: PoolClient, asOf: string, fallback?: number, available?: boolean, selected?:Choice|null): Promise<number> {
  const pick=selected===undefined?await goalChoice(db):selected;
  const r = (await db.query(`SELECT horizon_months AS h FROM ${goalPeriodsSource(available ?? await hasRevenueGoals(db))} WHERE horizon_months IN (3, 6, 12)
    AND $1::date BETWEEN month_start AND month_end ORDER BY (horizon_months=$2 AND month_start=$3::date) DESC NULLS LAST, updated_at DESC, horizon_months LIMIT 1`, [asOf,pick?.horizon??null,pick?.start??null])).rows[0];
  if (r) return Number(r.h);
  if (fallback !== undefined) return HORIZONS.includes(fallback) ? fallback : 3;
  const { rows: [actor] } = await db.query("SELECT app.current_seller_role() = 'owner' AS owner");
  return actor.owner ? horizonFacts(await getGoalHistory(db, asOf)).recommended : 3;
}

/** «کارنامه ابزارها» (0173): per tool, the promise kept at the start of the last `days`, what it brought and its uses. */
export async function getGoalScorecard(db: PoolClient, asOf: string, days = 30) {
  return (await db.query('SELECT public.goal_scorecard($1::date, $2) AS r', [asOf, days])).rows[0].r as import('@/lib/goal.mjs').ScorecardIn;
}

/** 0190: how the recovery was carried out on the running goal's days under the internal line (goal + 10%). */
export interface GoalExecution { behind_days: number; acted_days: number; rate: number | null; decisions_late: number }
export async function getGoalExecution(db: PoolClient, asOf: string): Promise<GoalExecution | null> {
  return (await db.query('SELECT public.goal_execution($1::date) AS e', [asOf])).rows[0].e;
}

/** 0196: were the sales recorded in full? Busy days (3+ invoices usual on that weekday) without an invoice; cash over the books. */
export interface GoalRecording {
  from: string; to: string; busy_days: number; silent_days: string[]; silent_n: number; allowed: number; cash_closes: number;
  cash_over_found: boolean; cash_over: number | null; cash_limit: number | null; cash_over_pct: number; complete: boolean; of_goal: boolean; rule: string;
}
export async function getGoalRecording(db: PoolClient, asOf: string): Promise<GoalRecording | null> {
  return (await db.query('SELECT public.goal_recording($1::date) AS r', [asOf])).rows[0].r;
}

/** 0196: the goal's profit so far and the store's costs over the same days (the books for the owner, else the fixed costs). */
export interface GoalCosts {
  from: string; to: string; days: number; period_days: number; profit: number; source: 'books' | 'fixed' | 'none'; expenses: number; after: number;
  fixed_monthly: number | null; period_expenses: number | null; books_owner_only: boolean; rises: { account: string; now_monthly: number; before_monthly: number }[]; rule: string;
}
export async function getGoalCosts(db: PoolClient, start: string, end: string, asOf: string): Promise<GoalCosts | null> {
  return (await db.query('SELECT public.goal_costs($1::date, $2::date, $3::date) AS c', [start, end, asOf])).rows[0].c;
}

/** 0197: a reached, ended goal and its public card (percentages only; the name if the owner said so). */
export interface SuccessCandidate {
  goal_id: string; horizon: number; start: string; end: string; target: number; actual: number; achieved_pct: number; growth_pct: number | null;
  card: { code: string; show_name: boolean; revoked: boolean } | null;
}
export async function getSuccessCandidates(db: PoolClient, asOf: string): Promise<SuccessCandidate[]> {
  return (await db.query('SELECT public.success_card_candidates($1::date) AS c', [asOf])).rows[0].c;
}
export async function createSuccessCard(db: PoolClient, goalId: string, showName: boolean): Promise<string> {
  return (await db.query('SELECT public.create_success_card($1, $2) AS c', [goalId, showName])).rows[0].c;
}
export async function revokeSuccessCard(db: PoolClient, code: string) {
  await db.query('SELECT public.revoke_success_card($1)', [code]);
}

// The first screen needs booked totals, not campaign proposals or their history.
export async function goalPreview(db: PoolClient, day: string) {
  const available = await hasRevenueGoals(db);
  const horizon = await activeHorizon(db,day,undefined,available);
  const {name,start,end} = await periodFor(db,day,horizon,available);
  const {rows:[a]} = await db.query(`
    WITH costs AS (
      SELECT invoice_id, bool_and(cost_price>0) ok FROM public.invoice_items
      WHERE seller_id=app.current_seller_id() GROUP BY invoice_id
    ), amounts AS (
      SELECT coalesce(sum(i.subtotal-i.discount_amount),0) sales, coalesce(sum(i.net_profit),0) profit,
        coalesce(sum(i.subtotal-i.discount_amount) FILTER(WHERE c.ok),0) costed
      FROM public.v_valid_invoices i LEFT JOIN costs c ON c.invoice_id=i.id
      WHERE i.status='completed' AND i.purchased_at >= app.day_start($1::date) AND i.purchased_at < app.day_start($2::date+1)
    )
    SELECT a.sales::float8 actual, a.profit::float8 profit, (100*a.costed/nullif(a.sales,0))::float8 covered,
      p.target_profit::float8 target_profit, round(100*a.profit/nullif(p.target_profit,0),1)::float8 progress,
      ${available?'(SELECT target::float8 FROM public.revenue_goals WHERE horizon_months=$3 AND month_start=$1::date)':'NULL::float8'} target,
      $4::date-$1::date+1 total, $2::date-$1::date+1 elapsed
    FROM amounts a LEFT JOIN public.profit_goals p ON p.horizon_months=$3 AND p.month_start=$1::date
  `,[start,day,horizon,end]);
  return {name,horizon,month_start:start,days_total:Number(a.total),days_elapsed:Number(a.elapsed),days_left:a.total-a.elapsed,
    time_pct:100*a.elapsed/a.total,profit_so_far:Number(a.profit),achieved_pct:a.progress as number|null,
    goal:a.target_profit==null?null:{target:Number(a.target_profit)},
    revenue:{actual:Number(a.actual),target:a.target as number|null,covered:a.covered as number|null,available}};
}
