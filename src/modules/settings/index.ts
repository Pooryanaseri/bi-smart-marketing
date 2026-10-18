import type { PoolClient } from 'pg';

/** Marketing settings the owner can change (messaging_settings; RLS lets only the owner update). */
export interface MarketingSettings {
  messaging_enabled: boolean;
  daily_message_cap: number;
  quiet_hours_start: string;
  quiet_hours_end: string;
  send_time_optimization: boolean;
  fatigue_max_unanswered: number;
  fatigue_cooldown_days: number;
  global_holdout_pct: number;
  global_holdout_since: string | null;
  monthly_marketing_budget: number | null;
  owner_notify_enabled: boolean;
  owner_notify_phone: string | null;
}

/** Daily SMS digest to the owner (migration 0051). The phone is the owner's own number. */
export async function setOwnerNotify(db: PoolClient, enabled: boolean, phone: string | null) {
  const { rowCount } = await db.query('UPDATE public.messaging_settings SET owner_notify_enabled = $1, owner_notify_phone = $2', [enabled, phone]);
  if (!rowCount) throw new Error('تنظیمات پیام‌رسانی این فروشگاه یافت نشد یا اجازه تغییر ندارید.');
}

export interface BudgetStatus { budget: number | null; spent: number; spent_messages: number; spent_wallet_credit: number; remaining: number | null; month_start: string }

export async function getBudgetStatus(db: PoolClient): Promise<BudgetStatus | null> {
  return (await db.query('SELECT public.marketing_budget_status(now()) AS r')).rows[0]?.r ?? null;
}

/** Monthly marketing budget in toman (null = no limit), migration 0050. */
export async function setMonthlyBudget(db: PoolClient, budget: number | null) {
  const { rowCount } = await db.query('UPDATE public.messaging_settings SET monthly_marketing_budget = $1', [budget]);
  if (!rowCount) throw new Error('تنظیمات پیام‌رسانی این فروشگاه یافت نشد یا اجازه تغییر ندارید.');
}

export async function getMarketingSettings(db: PoolClient): Promise<MarketingSettings | null> {
  return (await db.query(`SELECT messaging_enabled, daily_message_cap, quiet_hours_start::text, quiet_hours_end::text,
      send_time_optimization, fatigue_max_unanswered, fatigue_cooldown_days, global_holdout_pct::float8 AS global_holdout_pct,
      global_holdout_since::text, monthly_marketing_budget::float8 AS monthly_marketing_budget,
      owner_notify_enabled, owner_notify_phone FROM public.messaging_settings LIMIT 1`)).rows[0] ?? null;
}

/** Send-time optimization and message fatigue (migrations 0046, 0047). Bounds are enforced by the table's CHECKs. */
export async function setDeliverySettings(db: PoolClient, v: { sendTime: boolean; fatigueMax: number; cooldownDays: number }) {
  const { rowCount } = await db.query(
    'UPDATE public.messaging_settings SET send_time_optimization = $1, fatigue_max_unanswered = $2, fatigue_cooldown_days = $3',
    [v.sendTime, v.fatigueMax, v.cooldownDays]);
  if (!rowCount) throw new Error('تنظیمات پیام‌رسانی این فروشگاه یافت نشد یا اجازه تغییر ندارید.');
}
