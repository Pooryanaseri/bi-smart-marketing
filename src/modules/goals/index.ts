import type { PoolClient } from 'pg';
import { isoToJalali } from '@/lib/jalali.mjs';
import { MONTHS_FA } from '@/lib/goal.mjs';
import { jalaliMonthRange } from '@/modules/acquisition';

/**
 * «هدف سود این ماه» (migration 0140): a net-profit goal for the Jalali month, proposed from the store's own numbers
 * (baseline + what each tool can add, with its basis), set by the owner, and tracked day by day. The arithmetic is in SQL.
 */
export interface GoalLever {
  key: 'calls' | 'winback' | 'till'; monthly: number; basis: 'measured' | 'observed' | 'assumed' | 'none'; people?: number;
  rate?: number | null; per_person?: number | null; per_buyer?: number; per_order?: number; treated?: number;
  share?: number; acceptance?: number; unit_profit?: number; rules?: number; reached_90?: number; buyers_90?: number; shown_90?: number;
}
export interface GoalProposal {
  as_of: string; baseline: number; months: { from: string; to: string; net_profit: number }[]; orders_90: number; profit_90: number;
  per_order: number; last_year: number | null; levers: GoalLever[]; levers_total: number; cap: number | null; extra: number;
  proposed: number | null; dead_stock: { products: number; cash: number };
}
export interface GoalStatus {
  month_start: string; month_end: string; month_name: string; as_of: string;
  goal: { target: number; baseline: number; proposed: number | null; set_at: string; evidence: GoalProposal } | null;
  profit_so_far: number; profit_today: number; days_total: number; days_elapsed: number; days_left: number;
  pace: number | null; projection: number; state: 'none' | 'behind' | 'ahead' | 'reached'; remaining: number | null;
  per_day_needed: number | null; proposal: GoalProposal;
  history: { month_start: string; month_end: string; target: number; baseline: number; actual: number }[];
}

export function goalMonth(asOf: string) {
  const { jy, jm } = isoToJalali(asOf);
  return { ...jalaliMonthRange(jy, jm), name: `${MONTHS_FA[jm - 1]} ${new Intl.NumberFormat('fa-IR', { useGrouping: false }).format(jy)}` };
}

export async function getGoalStatus(db: PoolClient, asOf: string): Promise<GoalStatus> {
  const m = goalMonth(asOf);
  const r = (await db.query('SELECT public.goal_status($1::date, $2::date, $3::date) AS r', [m.start, m.end, asOf])).rows[0].r;
  return { ...r, month_name: m.name };
}

/** Owner: this month's goal (the proposal is recomputed on the server and kept as evidence). */
export async function setProfitGoal(db: PoolClient, asOf: string, target: number) {
  const m = goalMonth(asOf);
  return (await db.query('SELECT public.set_profit_goal($1::date, $2::date, $3::date, $4) AS r', [m.start, m.end, asOf, target])).rows[0].r as {
    target: number; baseline: number; proposed: number | null; stretch: number | null; too_high: boolean };
}
