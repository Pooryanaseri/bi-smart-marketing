// Returns analysis (migration 0085): where returns come from, what they cost and why. The statistics live in SQL
// (public.return_rates); a reason is recorded through public.set_return_reason.
import type { PoolClient } from 'pg';

export const REASONS = ['size_fit', 'defective', 'not_as_described', 'wrong_item', 'quality', 'late_delivery', 'changed_mind', 'other'] as const;
export type Reason = (typeof REASONS)[number];
export const isReason = (v: string): v is Reason => (REASONS as readonly string[]).includes(v);

export const REASON_FA: Record<Reason | 'unrecorded', string> = {
  size_fit: 'سایز یا اندازه', defective: 'معیوب یا آسیب‌دیده', not_as_described: 'مغایرت با توضیحات یا عکس', wrong_item: 'ارسال اشتباه',
  quality: 'کیفیت', late_delivery: 'دیر رسیدن', changed_mind: 'پشیمانی خریدار', other: 'سایر', unrecorded: 'ثبت‌نشده',
};

/** What a store can do about each reason (plain advice shown next to a group's top reason). */
export const REASON_HINT: Record<Reason, string> = {
  size_fit: 'جدول سایز دقیق‌تر و اندازه واقعی در توضیحات',
  defective: 'بازبینی پیش از ارسال و بسته‌بندی محکم‌تر',
  not_as_described: 'عکس و توضیحاتی که با کالا یکی باشد',
  wrong_item: 'کنترل سفارش پیش از بسته‌بندی',
  quality: 'بازبینی تأمین‌کننده یا قیمت',
  late_delivery: 'بازبینی پیک یا زمان ارسال اعلام‌شده',
  changed_mind: 'معمولاً قابل‌کنترل نیست؛ قانون بازگشت را روشن بگویید',
  other: '',
};

export type Dimension = 'overall' | 'product' | 'category' | 'payment' | 'discount' | 'channel' | 'customer';

export interface RateRow {
  dimension: Dimension; key: string; label: string | null; orders: number; returned: number;
  rate: number; lo: number; hi: number; verdict: 'store' | 'high' | 'low' | 'normal' | 'insufficient';
  return_cost: number; reasons: Partial<Record<Reason | 'unrecorded', number>>;
}

export async function getReturnRates(db: PoolClient, asOf: string, days: number): Promise<RateRow[]> {
  const { rows } = await db.query(`SELECT dimension, key, label, orders, returned, rate::float8 AS rate, lo::float8 AS lo, hi::float8 AS hi,
      verdict, return_cost::float8 AS return_cost, reasons FROM public.return_rates_fast($1::date, $2)`, [asOf, days]);
  return rows;
}

/** Any member; only a returned order of the store (checked in SQL). null clears it. */
export async function setReturnReason(db: PoolClient, invoiceId: string, reason: Reason | null, note: string | null) {
  await db.query('SELECT public.set_return_reason($1, $2, $3)', [invoiceId, reason, note]);
}

/** The most frequent recorded reason of a group, if any. */
export function topReason(reasons: RateRow['reasons']): Reason | null {
  const recorded = Object.entries(reasons).filter(([k]) => k !== 'unrecorded') as [Reason, number][];
  if (recorded.length === 0) return null;
  return recorded.sort((a, b) => b[1] - a[1])[0][0];
}
