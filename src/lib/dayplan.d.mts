export interface DayPlanItem { kind: 'suggestion' | 'winback' | 'calls' | 'till'; id?: string; title: string; expected: number; bulk: boolean }
export interface DayPlan { items: DayPlanItem[]; expected: number | null; coverage: number | null; headline: string; bulkCount: number; review: number }
export function buildDayPlan(x: {
  needed: number | null; source: 'goal' | 'normal'; suggestions?: { id: string; title: string; expected: number }[]; review?: number;
  winback?: { expected: number; people: number } | null; calls?: { count: number; expected: number } | null;
  till?: { expected: number; with: string; product: string } | null;
}): DayPlan;
