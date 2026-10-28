export const MONTHS_FA: string[];
export interface GoalStep { key: 'calls' | 'winback' | 'till' | 'dead'; monthly: number; href: string; title: string; why: string; basis: string }
export interface GoalLeverIn {
  key: string; monthly: number | string; basis: string; people?: number; rate?: number | null; per_person?: number | null; per_buyer?: number;
  per_order?: number; treated?: number; share?: number; acceptance?: number; unit_profit?: number;
}
export interface GoalProposalIn { baseline: number | string; extra: number | string; levers?: GoalLeverIn[]; dead_stock?: { products: number; cash: number | string } }
export interface GoalStatusIn {
  goal: { target: number | string } | null; state: string; profit_so_far: number | string; pace: number | string | null;
  projection: number | string; days_elapsed: number; days_left: number; per_day_needed: number | string | null;
}
export function goalVerdict(s: GoalStatusIn): { tone: 'good' | 'warn'; pct: number; projection: number | null; headline: string; detail: string } | null;
export function goalSteps(p: GoalProposalIn, o?: { callsToday?: number }): GoalStep[];
export function basisText(b: string): string;
export function proposalLine(p: GoalProposalIn): string;
