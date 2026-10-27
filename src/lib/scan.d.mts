import type { SaleLine } from './sales-file.mjs';
export interface ScanReport {
  from: string; to: string; days: number; orders: number; revenue: number; aov: number; customers: number; identifiedShare: number;
  regulars: number; regularShare: number; top20Share: number;
  leaving: { count: number; spendYear: number; examples: { name: string | null; since: number; usual: number; spendYear: number }[] };
  stopped: { count: number; monthly: number; examples: { name: string; last: string; monthly: number }[] };
  pair: { a: string; b: string; orders: number } | null; multiShare: number;
}
export function scanLines(lines: SaleLine[]): ScanReport | null;
