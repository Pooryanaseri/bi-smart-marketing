// Customer acquisition (migration 0079): where customers came from, what winning them cost (CAC),
// and what they are worth (CLV on the contribution margin, 0078). The arithmetic lives in SQL.
import type { PoolClient } from 'pg';
import { isoToJalali, jalaliToIso } from '@/lib/jalali.mjs';

export const CHANNELS = ['instagram', 'telegram', 'paid_search', 'organic_search', 'marketplace', 'referral', 'direct', 'offline', 'other'] as const;
export type Channel = (typeof CHANNELS)[number];

export const CHANNEL_FA: Record<Channel | 'unknown', string> = {
  instagram: 'اینستاگرام', telegram: 'تلگرام', paid_search: 'تبلیغات جستجو (گوگل)', organic_search: 'جستجوی طبیعی',
  marketplace: 'بازارگاه (دیجی‌کالا، باسلام، ترب)', referral: 'معرفی دوستان', direct: 'مستقیم (سایت)', offline: 'حضوری یا تلفنی',
  other: 'سایر', unknown: 'نامعلوم',
};

export const isChannel = (v: string): v is Channel => (CHANNELS as readonly string[]).includes(v);

export interface AcquisitionRow {
  channel: Channel | 'unknown'; new_customers: number; spend: number; spend_entered: number; referral_rewards: number;
  cac: number | null; avg_clv: number | null; avg_contribution: number | null; ltv_cac: number | null; payback: number | null;
  evidence: { from: string; to: string };
}

export async function getAcquisitionReport(db: PoolClient, asOf: string, days: number): Promise<AcquisitionRow[]> {
  const { rows } = await db.query(`SELECT channel, new_customers, spend::float8 AS spend, spend_entered::float8 AS spend_entered,
      referral_rewards::float8 AS referral_rewards, cac::float8 AS cac, avg_clv::float8 AS avg_clv, avg_contribution::float8 AS avg_contribution,
      ltv_cac::float8 AS ltv_cac, payback::float8 AS payback, evidence
    FROM public.acquisition_report($1::date, $2)`, [asOf, days]);
  return rows;
}

export interface SpendRow { id: string; channel: Channel; period_start: string; period_end: string; amount: number; note: string | null }

export async function listSpend(db: PoolClient, limit = 36): Promise<SpendRow[]> {
  return (await db.query(`SELECT id, channel, period_start::text, period_end::text, amount::float8 AS amount, note
    FROM public.acquisition_spend ORDER BY period_start DESC, channel LIMIT $1`, [limit])).rows;
}

/** First and last day (ISO) of a Jalali month. */
export function jalaliMonthRange(jy: number, jm: number): { start: string; end: string } {
  const start = jalaliToIso(jy, jm, 1);
  const next = jm === 12 ? jalaliToIso(jy + 1, 1, 1) : jalaliToIso(jy, jm + 1, 1);
  const end = new Date(Date.parse(`${next}T00:00:00Z`) - 864e5).toISOString().slice(0, 10);
  return { start, end };
}

/** The last n Jalali months up to the one containing `asOf`, newest first. */
export function recentJalaliMonths(asOf: string, n = 12): { jy: number; jm: number }[] {
  let { jy, jm } = isoToJalali(asOf);
  const out = [];
  for (let i = 0; i < n; i++) {
    out.push({ jy, jm });
    if (--jm === 0) { jm = 12; jy--; }
  }
  return out;
}

/** Owner only (RLS). One amount per channel and month: entering it again replaces it. */
export async function saveSpend(db: PoolClient, v: { channel: Channel; start: string; end: string; amount: number; note: string | null }) {
  await db.query(`INSERT INTO public.acquisition_spend (channel, period_start, period_end, amount, note) VALUES ($1, $2::date, $3::date, $4, $5)
    ON CONFLICT (seller_id, channel, period_start) DO UPDATE SET period_end = EXCLUDED.period_end, amount = EXCLUDED.amount, note = EXCLUDED.note`,
  [v.channel, v.start, v.end, v.amount, v.note]);
}

export async function deleteSpend(db: PoolClient, id: string) {
  const { rowCount } = await db.query('DELETE FROM public.acquisition_spend WHERE id = $1', [id]);
  if (!rowCount) throw new Error('این هزینه یافت نشد یا اجازه حذف ندارید.');
}

/** The owner corrects a customer's first-touch channel (null = unknown). */
export async function setCustomerChannel(db: PoolClient, customerId: string, channel: Channel | null) {
  const { rowCount } = await db.query('UPDATE public.customers SET acquisition_channel = $2 WHERE id = $1 AND erased_at IS NULL', [customerId, channel]);
  if (!rowCount) throw new Error('مشتری یافت نشد.');
}
