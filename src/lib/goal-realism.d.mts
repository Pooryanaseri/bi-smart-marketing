export const MIN_WINDOWS: number;
export interface Windows { count: number; separate: number; median: number | null; best: number | null; worst: number | null; growths?: number[] }
export function pastWindows(buckets: number[], months: number): Windows;
export interface HorizonFact { months: number; level: 'high' | 'medium' | 'low'; windows: Windows; evidence: string }
export function horizonFacts(h: { buckets: number[]; first_sale: string | null }): {
  monthsOfData: number; cv: number | null; horizons: HorizonFact[]; recommended: number; why: string; volatility: string | null;
};
export function judgeTarget(target: number, p: { baseline: number; proposed: number | null }, windows: { count: number; median: number | null; best: number | null }):
  { level: 'below' | 'realistic' | 'stretch' | 'beyond' | 'unproven'; tone: 'good' | 'warn' | 'bad'; title: string; detail: string } | null;
export interface GoalOption { level: 'reliable' | 'likely' | 'stretch'; title: string; target: number; evidence: string }
export function goalOptions(p: { baseline: number | string; proposed: number | string | null }, windows: { growths?: number[] } | null): GoalOption[];
