import type { SaleLine } from './sales-file.mjs';
export interface ScanReport {
  from: string; to: string; days: number; orders: number; revenue: number; aov: number; customers: number; identifiedShare: number;
  regulars: number; regularShare: number; top20Share: number;
  leaving: { count: number; spendYear: number; examples: { name: string | null; since: number; usual: number; spendYear: number }[] };
  stopped: { count: number; monthly: number; examples: { name: string; last: string; monthly: number }[] };
  pair: { a: string; b: string; orders: number } | null; multiShare: number;
  /** 0197: from the lines with a purchase price; profit90 only when the file covers 90+ days and 80%+ of sales has a cost */
  profit: { costShare: number; profit: number; margin: number; under: { lines: number; loss: number; examples: { name: string; loss: number; lines: number }[] }; profit90: number | null } | null;
  discount: { total: number; share: number };
}
export function scanLines(lines: SaleLine[]): ScanReport | null;
