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

/**
 * What it costs to serve an order (migration 0078): courier per shipped order, gateway fee % of the amount paid online,
 * cash-on-delivery fee, cost per returned order. null = not entered (counts as 0 in the cost to serve). Bounds by CHECKs.
 */
export interface CostSettings {
  ship_cost_per_order: number | null; payment_fee_pct: number | null; cod_fee_per_order: number | null; return_cost_per_order: number | null;
  /** monthly cost of holding stock, % of its cost (migration 0080) */
  holding_cost_pct_month: number | null;
}

export async function getCostSettings(db: PoolClient): Promise<CostSettings> {
  const r = (await db.query(`SELECT ship_cost_per_order::float8 AS ship_cost_per_order, payment_fee_pct::float8 AS payment_fee_pct,
      cod_fee_per_order::float8 AS cod_fee_per_order, return_cost_per_order::float8 AS return_cost_per_order,
      holding_cost_pct_month::float8 AS holding_cost_pct_month
    FROM public.analytics_settings LIMIT 1`)).rows[0];
  return r ?? { ship_cost_per_order: null, payment_fee_pct: null, cod_fee_per_order: null, return_cost_per_order: null, holding_cost_pct_month: null };
}

/** The store may have no analytics_settings row yet: upsert (seller_id comes from the claims through the table's trigger). */
export async function setCostSettings(db: PoolClient, v: CostSettings) {
  await db.query(`INSERT INTO public.analytics_settings (ship_cost_per_order, payment_fee_pct, cod_fee_per_order, return_cost_per_order, holding_cost_pct_month)
    VALUES ($1, $2, $3, $4, $5)
    ON CONFLICT (seller_id) DO UPDATE SET ship_cost_per_order = EXCLUDED.ship_cost_per_order, payment_fee_pct = EXCLUDED.payment_fee_pct,
      cod_fee_per_order = EXCLUDED.cod_fee_per_order, return_cost_per_order = EXCLUDED.return_cost_per_order,
      holding_cost_pct_month = EXCLUDED.holding_cost_pct_month`,
    [v.ship_cost_per_order, v.payment_fee_pct, v.cod_fee_per_order, v.return_cost_per_order, v.holding_cost_pct_month]);
}

/** Send-time optimization and message fatigue (migrations 0046, 0047). Bounds are enforced by the table's CHECKs. */
export async function setDeliverySettings(db: PoolClient, v: { sendTime: boolean; fatigueMax: number; cooldownDays: number }) {
  const { rowCount } = await db.query(
    'UPDATE public.messaging_settings SET send_time_optimization = $1, fatigue_max_unanswered = $2, fatigue_cooldown_days = $3',
    [v.sendTime, v.fatigueMax, v.cooldownDays]);
  if (!rowCount) throw new Error('تنظیمات پیام‌رسانی این فروشگاه یافت نشد یا اجازه تغییر ندارید.');
}

/** Shop order webhooks (migration 0055). Event counts are visible to the owner only (RLS). */
export interface ShopIntegration {
  id: string; kind: 'woocommerce' | 'generic'; name: string; enabled: boolean; secret_version: number;
  events_received: number; last_event_at: string | null; created_at: string;
  queued: number; processed: number; skipped: number; failed: number; rejected_rows: number; last_error: string | null;
}

export async function listShopIntegrations(db: PoolClient): Promise<ShopIntegration[]> {
  return (await db.query(`
    SELECT i.id, i.kind, i.name, i.enabled, i.secret_version, i.events_received, i.last_event_at::text, i.created_at::text,
           count(e.id) FILTER (WHERE e.status IN ('queued', 'processing'))::int AS queued,
           count(e.id) FILTER (WHERE e.status = 'processed')::int AS processed,
           count(e.id) FILTER (WHERE e.status = 'skipped')::int AS skipped,
           count(e.id) FILTER (WHERE e.status = 'failed')::int AS failed,
           coalesce(sum(coalesce((e.result #>> '{invoices,rejected}')::int, 0) + coalesce((e.result #>> '{customers,rejected}')::int, 0)), 0)::int AS rejected_rows,
           (array_agg(e.error ORDER BY e.received_at DESC) FILTER (WHERE e.status = 'failed'))[1] AS last_error
      FROM public.shop_integrations i
      LEFT JOIN public.shop_events e ON e.seller_id = i.seller_id AND e.integration_id = i.id
     GROUP BY i.id ORDER BY i.created_at`)).rows;
}

export async function createShopIntegration(db: PoolClient, kind: string, name: string): Promise<string> {
  return (await db.query('SELECT public.create_shop_integration($1, $2) AS id', [kind, name])).rows[0].id;
}

/** enabled null = keep the current state (key rotation). */
export async function setShopIntegration(db: PoolClient, id: string, enabled: boolean | null, rotate: boolean) {
  await db.query('SELECT public.set_shop_integration($1, $2, $3)', [id, enabled, rotate]);
}
