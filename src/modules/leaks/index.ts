import type { PoolClient } from 'pg';

/**
 * «نشتی سود» (migration 0147): money lost quietly in the last 30 days, owner only — prices that did not follow the
 * purchase price, lines sold at a loss, outsized hand-given discounts, old unpaid credit. Each with its rule, examples
 * and where to fix it. Nothing changes automatically.
 */
export interface Leak {
  key: 'stale_prices' | 'loss_lines' | 'manual_discounts' | 'credit'; amount: number; count: number; rule: string; link: string;
  examples: Record<string, unknown>[]; below_cost?: number; cash?: number; store_share?: number;
}
export interface Leaks { as_of: string; from: string; leaks: Leak[]; total: number }

export async function getLeaks(db: PoolClient, asOf: string): Promise<Leaks> {
  const r = (await db.query('SELECT public.profit_leaks($1::date) AS r', [asOf])).rows[0].r;
  return { ...r, total: Number(r.total), leaks: r.leaks.map((l: Leak) => ({ ...l, amount: Number(l.amount), count: Number(l.count) })) };
}

export const LEAK_FA: Record<Leak['key'], { title: string; fix: string }> = {
  stale_prices: { title: 'قیمت‌هایی که با گران شدن خرید بالا نرفته‌اند', fix: 'قیمت فروش را بازبینی کنید' },
  loss_lines: { title: 'فروش زیر قیمت تمام‌شده', fix: 'تخفیف یا قیمت این کالاها را ببینید' },
  manual_discounts: { title: 'تخفیف دستی بیش از معمول', fix: 'با فروشنده درباره سقف تخفیف صحبت کنید' },
  credit: { title: 'نسیه‌ای که بیش از ۳۰ روز مانده', fix: 'پیگیری وصول طلب‌ها' },
};
