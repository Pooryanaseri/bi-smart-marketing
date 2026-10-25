export type Tone = 'good' | 'bad' | 'flat' | 'none';
type N = number | string | null | undefined;
export function toman(v: N): string;
export function change(cur: N, prev: N): number | null;
export function judge(cur: N, prev: N, opts?: { lowerIsBetter?: boolean; kind?: 'amount' | 'ratio'; vs?: string; tolerance?: number }): { tone: Tone; text: string };
export interface PeriodFigures { revenue?: N; net_profit?: N; orders?: N; aov?: N; customers?: N; new_customers?: N; discount_cost?: N }
export function explainSales(cur: PeriodFigures, prev: PeriodFigures, opts?: { period?: string; vs?: string }):
  { tone: Tone; headline: string; reasons: string[]; next: string | null; link: string | null };
export function explainBooks(p: { revenue?: N; cogs?: N; gross?: N; expenses?: N; net?: N; adjustments?: N }):
  { tone: 'good' | 'bad' | 'none'; headline: string; notes: string[] };
