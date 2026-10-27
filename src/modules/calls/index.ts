import type { PoolClient } from 'pg';

/**
 * «۵ تماس امروز» (migration 0131): regulars who are late, to call in person, with the reason and a short script;
 * one tap records what came of it. The rules (who, consent, cool-down) are in SQL.
 */
export interface CallRow {
  customer_id: string; name: string; code: string; phone: string; days_since: number; usual_days: number;
  year_spend: number; year_profit: number; orders: number; favourite: string | null;
}
export interface CallResults { days: number; calls: number; reached: number; buyers: number; revenue: number; net_profit: number }
export const OUTCOMES = ['will_buy', 'reached', 'no_answer', 'not_interested', 'wrong_number'] as const;
export type Outcome = (typeof OUTCOMES)[number];

export async function getCalls(db: PoolClient, asOf: string): Promise<{ list: CallRow[]; results: CallResults }> {
  const list = (await db.query('SELECT * FROM public.call_list($1::date, 5)', [asOf])).rows.map((r) => ({
    ...r, year_spend: Number(r.year_spend), year_profit: Number(r.year_profit) }));
  const results = (await db.query('SELECT public.call_results(30) AS r')).rows[0].r;
  return { list, results: { ...results, revenue: Number(results.revenue), net_profit: Number(results.net_profit) } };
}

export async function recordCall(db: PoolClient, customerId: string, outcome: Outcome, asOf: string) {
  // one record per customer per day: a second tap the same day changes nothing
  await db.query('SELECT public.record_call($1, $2, NULL, $3)', [customerId, outcome, `call:${customerId}:${asOf}`]);
}

/** What to say: true facts only, no discount, no deadline (GR-05, GR-06). */
export function callScript(name: string, store: string, favourite: string | null): string {
  const first = name.split(' ')[0];
  return `سلام ${first} عزیز، از ${store} تماس می‌گیرم. مدتی است خدمت نرسیده‌اید و خواستم حالتان را بپرسم.${favourite ? ` اگر از ${favourite} چیزی لازم دارید، با کمال میل برایتان کنار می‌گذاریم.` : ''}`;
}
