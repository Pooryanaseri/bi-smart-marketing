export const MONTHS_FA: string[];
export const HORIZONS: number[];
export const HORIZON_FA: Record<number, string>;
export const TOOLS: Record<string, { label: string; href: string }>;
export function pct(v: number | string | null | undefined): string;
export interface GoalStep { key: string; monthly: number; once: number; href: string; title: string; why: string; basis: string; minutes: number; perMinute: number }
export interface GoalLeverIn {
  key: string; monthly: number | string; once?: number | string; basis: string; people?: number; rate?: number | null; per_person?: number | null;
  per_buyer?: number; per_order?: number; treated?: number; share?: number; acceptance?: number; unit_profit?: number; products?: number;
  avg_cart?: number; kinds?: { kind: string; year: number; treated: number }[];
  // 0170: pre-orders, bundles, wholesale
  units?: number; items?: number; margin?: number; proposed?: number; live?: number; uplift_pp?: number | string;
  buyers?: number; orders?: number; hand_discount?: number | string; tier_pct?: number | string; tiers_set?: boolean;
  // 0171: profit leaks; the price tool's products with competitor prices
  with_competitors?: number;
  // 0174: learned rates; 0176: what the goal counts
  weight?: number | string; unused?: boolean; counted_monthly?: number | string; counted_once?: number | string;
  judged?: number; picked_up?: number;
  stale_products?: number; stale_amount?: number | string; below_cost?: number; discount_members?: number; discount_amount?: number | string; discount_net?: number | string;
}
export interface GoalProposalIn {
  baseline: number | string; extra: number | string; run_rate?: number | string; season_index?: number | string; season_basis?: string;
  horizon_months?: number; potential_total?: number | string; levers_total?: number | string; levers?: GoalLeverIn[]; dead_stock?: { products: number; cash: number | string };
}
export interface GoalStatusIn {
  goal: { target: number | string; growth_pct?: number | string | null } | null; state: string; profit_so_far: number | string;
  pace: number | string | null; projection: number | string; days_elapsed: number; days_left: number; per_day_needed: number | string | null;
  achieved_pct?: number | string | null; time_pct?: number | string | null; projected_pct?: number | string | null;
  growth_so_far_pct?: number | string | null; vs_last_year_pct?: number | string | null;
}
export function goalVerdict(s: GoalStatusIn): {
  tone: 'good' | 'warn'; pct: number; projection: number | null; projectedPct: number | string | null | undefined;
  headline: string; detail: string; percent: string; growth: string; yoy: string } | null;
export function goalSteps(p: GoalProposalIn, o?: { callsToday?: number }): GoalStep[];
export function basisText(b: string): string;
export function proposalLine(p: GoalProposalIn): string;
export interface ScorecardTool { key: string; promised: number | string | null; realized: number | string | null; basis: string; uses: number | null; measured?: number | null }
export interface ScorecardIn { days: number; from?: string; promise_as_of?: string | null; tools: ScorecardTool[] }
export interface ScorecardRow { key: string; label: string; href: string; promised: number | null; promisedToday: boolean; realized: number | null;
  uses: number | null; basis: string; verdict: { tone: 'good' | 'warn' | 'bad' | 'neutral'; text: string } }
export function scorecardRows(card: ScorecardIn, levers?: { key: string; monthly: number | string; once?: number | string }[]): ScorecardRow[];
export function fitDay(steps: GoalStep[], minutes: number | null | undefined): { fits: string[]; used: number; budget: number | null };
export function minutesText(m: number): string;
export const STEP_MINUTES: Record<string, (l: GoalLeverIn, callsToday?: number) => number>;
export function countedText(l: { weight?: number | string; unused?: boolean }): string;
export const GOAL_PROMISE: string;
export function revenueFollowUp(path: { shortfall: number } | null, levers: GoalLeverIn[]):
  {href: string; label: string; evidence: string; reason: string} | null;
