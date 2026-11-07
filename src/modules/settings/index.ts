import type { PoolClient } from 'pg';
import { SETTING_DEFAULTS } from '@/lib/business-profile.mjs';
import { faDec, faInt } from '@/lib/format';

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
  owner_brief_enabled: boolean;
  owner_bale_code: string;
  owner_bale_linked: boolean;
  review_url: string | null;
  /** where a message's short link lands (0095); null = no link */
  click_url: string | null;
  /** one question after a purchase (0100) */
  feedback_enabled: boolean;
  feedback_after_days: number;
  /** campaign messages by Bale for linked customers (0101) */
  bale_preferred: boolean;
  /** a greeting on the customer's birthday (0102) */
  birthday_enabled: boolean;
  /** the owner's birthday discount, % (0103); null = greeting only */
  birthday_discount_pct: number | null;
  /** the evening reminder on Bale when no sale was recorded (0163) */
  sale_reminder_enabled: boolean;
}

/** Daily SMS digest to the owner (migration 0051). The phone is the owner's own number. */
export async function setOwnerNotify(db: PoolClient, enabled: boolean, phone: string | null, brief = false) {
  // 0136: the morning brief (yesterday's sales, today's calls) rides on the same digest
  const { rowCount } = await db.query('UPDATE public.messaging_settings SET owner_notify_enabled = $1, owner_notify_phone = $2, owner_brief_enabled = $3', [enabled, phone, brief]);
  if (!rowCount) throw new Error('تنظیمات پیام‌رسانی این فروشگاه یافت نشد یا اجازه تغییر ندارید.');
}

/** The evening reminder on Bale (0163): owner only (the column grant and RLS decide; audited). */
export async function setSaleReminder(db: PoolClient, enabled: boolean) {
  const { rowCount } = await db.query('UPDATE public.messaging_settings SET sale_reminder_enabled = $1', [enabled]);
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
      owner_notify_enabled, owner_notify_phone, owner_brief_enabled, owner_bale_code, owner_bale_chat_id IS NOT NULL AS owner_bale_linked, review_url, click_url, feedback_enabled, feedback_after_days, bale_preferred, birthday_enabled, birthday_discount_pct::float8 AS birthday_discount_pct, sale_reminder_enabled FROM public.messaging_settings LIMIT 1`)).rows[0] ?? null;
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

/** What kind of store this is (migration 0093): the owner's answers; null until they are given. */
export interface StoreProfile {
  industry_key: string; sales_channels: string[]; purchase_cycle: string; avg_ticket: number | null;
  has_inventory: boolean; customer_type: string; seasonal: boolean; preset_applied_at: string | null;
}

export async function getBusinessProfile(db: PoolClient): Promise<StoreProfile | null> {
  return (await db.query(`SELECT industry_key, sales_channels, purchase_cycle, avg_ticket::float8 AS avg_ticket, has_inventory,
      customer_type, seasonal, preset_applied_at::text FROM public.business_profiles LIMIT 1`)).rows[0] ?? null;
}

/** The average valid invoice of the last 90 days, next to the owner's estimate. */
export async function getActualAov(db: PoolClient): Promise<{ aov: number | null; orders: number }> {
  const r = (await db.query(`SELECT avg(total_amount)::float8 AS aov, count(*)::int AS orders FROM public.v_valid_invoices
    WHERE purchased_at >= now() - interval '90 days'`)).rows[0];
  return { aov: r?.aov ?? null, orders: r?.orders ?? 0 };
}

export interface ProfileChange { param: string; from: number | null; to: number | null }

/** Owner only (the function checks). With applyPreset the industry's starting thresholds are written; returns what changed. */
export async function applyBusinessProfile(db: PoolClient, profile: object, applyPreset: boolean): Promise<ProfileChange[]> {
  return (await db.query('SELECT public.apply_business_profile($1::jsonb, $2) AS r', [JSON.stringify(profile), applyPreset])).rows[0].r.changes;
}

/** The store's current thresholds next to its industry's starting values: what «apply» would change. */
export async function getPresetComparison(db: PoolClient, p: StoreProfile): Promise<{ param: string; current: number; preset: number }[]> {
  const preset: Record<string, number> = (await db.query('SELECT app.industry_preset($1, $2) AS p', [p.industry_key, p.purchase_cycle])).rows[0].p;
  const row = (await db.query(`SELECT ${Object.keys(SETTING_DEFAULTS).join(', ')} FROM public.analytics_settings LIMIT 1`)).rows[0] ?? {};
  const stock = ['dead_stock_days', 'velocity_window_days', 'restock_cover_days'];
  return Object.keys(SETTING_DEFAULTS).filter((k) => k in preset && (p.has_inventory || !stock.includes(k)))
    .map((k) => ({ param: k, current: Number(row[k] ?? SETTING_DEFAULTS[k]), preset: Number(preset[k]) }));
}

/** A threshold change measured from the store's own sales (migration 0094), waiting for the owner. */
export interface CalibrationProposal {
  id: string; kind: 'recency' | 'dead_stock'; as_of: string; status: string;
  current_values: Record<string, number>; proposed_values: Record<string, number>;
  evidence: { gaps: number; customers?: number; products?: number; p50: number; p80?: number; p95: number; share_beyond_current: number | null; window_days: number };
  decided_at: string | null; decision_note: string | null;
}

export async function listCalibrations(db: PoolClient): Promise<CalibrationProposal[]> {
  return (await db.query(`SELECT id, kind, as_of::text, status, current_values, proposed_values, evidence, decided_at::text, decision_note
    FROM public.calibration_proposals WHERE status <> 'superseded' ORDER BY (status = 'pending') DESC, created_at DESC LIMIT 6`)).rows;
}

export async function decideCalibration(db: PoolClient, id: string, approve: boolean, note: string | null) {
  await db.query('SELECT public.decide_calibration($1, $2, $3)', [id, approve, note]);
}

const day = (n: number) => `${faInt(n)} روز`;

/** The proposal in plain words: what changes, and the numbers it rests on (GR-09). */
export function calibrationText(p: CalibrationProposal): { title: string; change: string; evidence: string } {
  const e = p.evidence, c = p.current_values, v = p.proposed_values;
  const beyond = e.share_beyond_current == null ? null : faDec(Number(e.share_beyond_current) * 100);
  if (p.kind === 'recency') {
    return {
      title: 'مرزهای فعال / در خطر / رفته از روی خرید مشتریان شما',
      change: `از ${day(c.r_recent_days)} / ${day(c.r_at_risk_days)} / ${day(c.r_churned_days)} به ${day(v.r_recent_days)} / ${day(v.r_at_risk_days)} / ${day(v.r_churned_days)}`,
      evidence: `${faInt(e.gaps)} بار خرید دوباره از ${faInt(e.customers ?? 0)} مشتری در ${faInt(e.window_days)} روز گذشته (فقط فاکتورهای معتبر):`
        + ` نیمی از مشتریان تا ${day(e.p50)} بعد دوباره خریده‌اند، ۸۰٪ تا ${day(e.p80 ?? 0)} و ۹۵٪ تا ${day(e.p95)}.`
        + (beyond == null ? '' : ` با مرز فعلی رفتن مشتری، ${beyond}٪ از بازگشت‌ها بعد از «رفته» شدن مشتری اتفاق افتاده است.`)
        + ' مشتری‌ای که هنوز برنگشته در این شمارش نیست، پس عدد واقعی کمی بیشتر است.',
    };
  }
  return {
    title: 'کالای راکد از روی فاصله فروش کالاهای شما',
    change: `از ${day(c.dead_stock_days)} بدون فروش به ${day(v.dead_stock_days)}`,
    evidence: `${faInt(e.gaps)} فاصله بین دو روز فروش، از ${faInt(e.products ?? 0)} کالا در ${faInt(e.window_days)} روز گذشته (فقط فاکتورهای معتبر):`
      + ` میانه ${day(e.p50)} و ۹۵٪ کمتر از ${day(e.p95)}؛ کالایی که بیش از این نفروخته، به احتمال زیاد واقعاً راکد است.`
      + (beyond == null ? '' : ` با مرز فعلی، ${beyond}٪ فاصله‌ها از آن بیشتر بوده است.`)
      + ' این عدد از کالاهای پرفروش‌تر بیشتر اثر می‌گیرد؛ برای کالای کم‌فروش آن را با تجربه خودتان بسنجید.',
  };
}

/** Owner: where a message's short link lands (0095); null removes the link from messages. https only (CHECK). */
export async function setClickUrl(db: PoolClient, url: string | null) {
  const { rowCount } = await db.query('UPDATE public.messaging_settings SET click_url = $1', [url]);
  if (!rowCount) throw new Error('تنظیمات پیام‌رسانی این فروشگاه یافت نشد یا اجازه تغییر ندارید.');
}

/** Messages sent in the last 30 days and how many were clicked (a click counts once per message). */
export async function getClickStats(db: PoolClient): Promise<{ sent: number; clicked: number }> {
  return (await db.query(`SELECT count(*) FILTER (WHERE sent_at >= now() - interval '30 days')::int AS sent,
      count(*) FILTER (WHERE sent_at >= now() - interval '30 days' AND clicked_at IS NOT NULL)::int AS clicked
    FROM public.campaign_logs`)).rows[0];
}

/** RFM amounts in today's toman by the store's own price index (0097); owner only in the UI. */
export async function getInflationAdjust(db: PoolClient): Promise<boolean> {
  return (await db.query('SELECT inflation_adjust FROM public.analytics_settings LIMIT 1')).rows[0]?.inflation_adjust ?? false;
}

export async function setInflationAdjust(db: PoolClient, on: boolean) {
  await db.query(`INSERT INTO public.analytics_settings (inflation_adjust) VALUES ($1)
    ON CONFLICT (seller_id) DO UPDATE SET inflation_adjust = EXCLUDED.inflation_adjust`, [on]);
}

/** SMS-consented numbers that do not receive SMS, by reason (migration 0099). */
export interface SmsReachability { consented: number; undeliverable: number; blocked: number; invalid_number: number; repeated_failure: number }

export async function getSmsReachability(db: PoolClient): Promise<SmsReachability> {
  return (await db.query('SELECT public.sms_reachability() AS r')).rows[0].r;
}

/** Owner: the customer says SMS reaches them again (the function checks the role). */
export async function clearSmsUndeliverable(db: PoolClient, customerId: string) {
  await db.query('SELECT public.clear_sms_undeliverable($1)', [customerId]);
}

/** Owner: the post-purchase question on or off, and how many days after the purchase (0100). */
export async function setFeedbackSettings(db: PoolClient, enabled: boolean, afterDays: number, reviewUrl: string | null = null) {
  // 0137: the store's public review page, offered only to a customer who answered «very satisfied»
  const { rowCount } = await db.query('UPDATE public.messaging_settings SET feedback_enabled = $1, feedback_after_days = $2, review_url = $3', [enabled, afterDays, reviewUrl]);
  if (!rowCount) throw new Error('تنظیمات پیام‌رسانی این فروشگاه یافت نشد یا اجازه تغییر ندارید.');
}

/** Owner: send campaign messages by Bale to linked customers (0101). */
export async function setBalePreferred(db: PoolClient, on: boolean) {
  const { rowCount } = await db.query('UPDATE public.messaging_settings SET bale_preferred = $1', [on]);
  if (!rowCount) throw new Error('تنظیمات پیام‌رسانی این فروشگاه یافت نشد یا اجازه تغییر ندارید.');
}

export async function getBaleLinked(db: PoolClient): Promise<{ linked: number; sent30: number }> {
  return (await db.query(`SELECT (SELECT count(*) FROM public.customers WHERE consent_bale)::int AS linked,
      (SELECT count(*) FROM public.campaign_logs WHERE provider = 'bale' AND sent_at >= now() - interval '30 days')::int AS sent30`)).rows[0];
}

/** Owner: the birthday greeting on or off (0102). */
export async function setBirthdayEnabled(db: PoolClient, on: boolean, discountPct: number | null = null) {
  const { rowCount } = await db.query('UPDATE public.messaging_settings SET birthday_enabled = $1, birthday_discount_pct = $2', [on, discountPct]);
  if (!rowCount) throw new Error('تنظیمات پیام‌رسانی این فروشگاه یافت نشد یا اجازه تغییر ندارید.');
}

export async function getBirthdayCoverage(db: PoolClient): Promise<{ with_birthday: number; consented: number }> {
  return (await db.query(`SELECT count(*) FILTER (WHERE birth_date IS NOT NULL AND consent_sms)::int AS with_birthday,
      count(*) FILTER (WHERE consent_sms)::int AS consented FROM public.customers WHERE erased_at IS NULL`)).rows[0];
}
