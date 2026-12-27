import { toLatinDigits } from './digits.mjs';
export function amount(v: unknown, max = 1e12) {
  const s = toLatinDigits(v).trim();
  if (!/^(?:\d+|\d{1,3}(?:[,٬]\d{3})+)$/.test(s)) return null;
  const n = Number(s.replace(/[,٬]/g, ''));
  return n <= max ? n : null;
}
export function netRange(mid: number, lo: number, hi: number, fee: number | null, other: number | null) {
  if (
    fee == null ||
    other == null ||
    ![mid, lo, hi, fee, other].every(Number.isFinite) ||
    fee < 0 ||
    other < 0 ||
    lo > hi
  )
    return null;
  const sum = fee + other;
  return { estimate: mid - sum, lower: lo - sum, upper: hi - sum };
}
export type Ledger = {
  store_id: string;
  agent: string;
  renewal: 'new' | 'renewed' | 'lost' | 'ongoing';
  pilot: boolean;
  minutes: number;
  hourly: number;
  earned: number;
  marketing: number;
  other_cost: number;
};
export function portfolio(rows: Ledger[]) {
  const loads = new Map<string, number>();
  let earned = 0,
    cost = 0,
    renewed = 0,
    lost = 0;
  for (const r of rows) {
    loads.set(r.agent, (loads.get(r.agent) ?? 0) + r.minutes);
    earned += Number(r.earned);
    cost += Number(r.other_cost) + Number(r.marketing) + (r.hourly * r.minutes) / 60;
    if (r.renewal === 'renewed') renewed++;
    if (r.renewal === 'lost') lost++;
  }
  return {
    loads,
    earned,
    cost: Math.round(cost),
    net: earned - Math.round(cost),
    renewed,
    due: renewed + lost,
  };
}
