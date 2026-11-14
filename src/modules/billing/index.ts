import type { PoolClient } from 'pg';

/** The store's subscription (0116): app.subscription_state as JSON. */
export interface SubscriptionState {
  state: 'unmanaged' | 'trial' | 'active' | 'grace' | 'expired';
  plan?: string; trial_ends_at?: string; paid_until?: string | null; ends_at?: string; stops_at?: string;
}
export interface Plan {
  key: string; name_fa: string; monthly_toman: number;
  /** 0178: support level and success fee terms (rate NULL = no success fee) */
  support: 'monitor' | 'standard' | 'dedicated'; success_rate_pct: number | null; success_cap_multiple: number;
  /** 0180: a tiered plan's floor (the small store's monthly price); NULL = not priced by size */
  floor_monthly_toman: number | null;
}
export interface Payment { id: string; kind: 'subscription' | 'success_fee'; months: number; amount_rial: number; status: 'pending' | 'paid' | 'failed'; ref_id: string | null; created_at: string; paid_at: string | null }

export const STATE_FA: Record<SubscriptionState['state'], string> = {
  unmanaged: 'بدون اشتراک (مدیریت‌شده توسط ارائه‌دهنده)', trial: 'دوره رایگان', active: 'فعال', grace: 'تمام شده (مهلت پرداخت)', expired: 'متوقف',
};

export async function getSubscription(db: PoolClient): Promise<SubscriptionState> {
  return (await db.query('SELECT public.subscription_status() AS s')).rows[0].s;
}
export async function listPlans(db: PoolClient): Promise<Plan[]> {
  return (await db.query('SELECT key, name_fa, monthly_toman::float8 AS monthly_toman, support, success_rate_pct::float8 AS success_rate_pct, success_cap_multiple::float8 AS success_cap_multiple, floor_monthly_toman::float8 AS floor_monthly_toman FROM public.billing_plans ORDER BY monthly_toman')).rows;
}
export async function listPayments(db: PoolClient): Promise<Payment[]> {
  return (await db.query(`SELECT id, kind, months, amount_rial::float8 AS amount_rial, status, ref_id, created_at, paid_at
    FROM public.billing_payments ORDER BY created_at DESC LIMIT 20`)).rows;
}
export async function startPayment(db: PoolClient, plan: string, months: number, gateway: string, key: string, coupon: string | null = null) {
  return (await db.query('SELECT public.billing_start($1, $2, $3, $4, $5) AS r', [plan, months, gateway, key, coupon])).rows[0].r as
    { id: string; amount_rial: number; status: string; authority: string | null; months: number };
}
/** 0178: the success fees of ended terms, settled now if due (idempotent), newest first. Owner only. */
export interface SuccessFee {
  id: string; plan_key: string; months: number; period_start: string | null; period_end: string | null;
  baseline: number | null; target: number | null; actual: number | null; extra: number | null; achievement: number | null;
  rate_pct: number; factor: number; cap_toman: number; fee_toman: number; status: 'none' | 'due' | 'paid' | 'waived';
  evidence: Record<string, unknown> & { reason?: string; uncapped_toman?: number }; waive_reason: string | null; computed_at: string;
}
export async function settleFees(db: PoolClient, asOf: string): Promise<SuccessFee[]> {
  return (await db.query('SELECT public.success_fees_settle($1::date) AS f', [asOf])).rows[0].f;
}
export async function startFeePayment(db: PoolClient, fee: string, gateway: string, key: string) {
  return (await db.query('SELECT public.billing_pay_fee($1, $2, $3) AS r', [fee, gateway, key])).rows[0].r as
    { id: string; amount_rial: number; status: string; authority: string | null };
}
export async function setAuthority(db: PoolClient, id: string, authority: string | null) {
  await db.query('SELECT public.billing_set_authority($1, $2)', [id, authority]);
}

/** What the recommended-tier card reads (the owner's own store, under RLS); the rule is recommendTier in billing.mjs. */
export async function tierSignals(db: PoolClient, band: string | null): Promise<import('@/lib/billing.mjs').TierSignals> {
  const r = (await db.query(`SELECT
      (SELECT owner_minutes_per_day FROM public.analytics_settings) AS minutes,
      (SELECT count(*) FROM public.products p WHERE p.id IN (SELECT it.product_id FROM public.invoice_items it
         JOIN public.v_valid_invoices i ON i.seller_id = it.seller_id AND i.id = it.invoice_id
        WHERE i.status = 'completed' AND i.purchased_at >= now() - interval '90 days')) AS sold,
      (SELECT count(*) FROM public.products p WHERE p.cost_price = 0 AND p.id IN (SELECT it.product_id FROM public.invoice_items it
         JOIN public.v_valid_invoices i ON i.seller_id = it.seller_id AND i.id = it.invoice_id
        WHERE i.status = 'completed' AND i.purchased_at >= now() - interval '90 days')) AS no_cost,
      (SELECT count(*) FROM public.customers c WHERE c.erased_at IS NULL) AS customers,
      (SELECT count(*) FROM public.customers c WHERE c.erased_at IS NULL AND coalesce(c.phone, '') <> '' AND c.marketing_consent
          AND NOT c.archived_for_marketing) AS reachable,
      (SELECT count(*) FILTER (WHERE (x ->> 'unused')::boolean AND (x ->> 'monthly')::numeric + coalesce((x ->> 'once')::numeric, 0) > 0)
         FROM (SELECT c.levers FROM public.goal_levers_cache c WHERE c.role = 'owner' ORDER BY c.computed_at DESC LIMIT 1) l,
              jsonb_array_elements(l.levers -> 'levers') x) AS unused,
      (SELECT count(*) FROM public.goal_levers_cache c WHERE c.role = 'owner') AS cached,
      (SELECT count(*) FROM public.seller_members m WHERE m.status = 'active') AS members`)).rows[0];
  return {
    minutes: r.minutes == null ? null : Number(r.minutes), sold: Number(r.sold), noCost: Number(r.no_cost),
    customers: Number(r.customers), reachable: Number(r.reachable), unusedTools: Number(r.cached) > 0 ? Number(r.unused) : null,
    members: Number(r.members), band,
  };
}

/** Lengths on sale and their discount (0119). */
export interface Duration { months: number; discount_pct: number }
export async function listDurations(db: PoolClient): Promise<Duration[]> {
  return (await db.query('SELECT months, discount_pct::float8 AS discount_pct FROM public.billing_durations ORDER BY months')).rows;
}
/** What the store would pay: the same computation as billing_start. */
export interface Quote { size?: import('@/lib/billing.mjs').StoreSize | null; ok: boolean; reason?: 'plan' | 'months' | 'coupon'; list_rial?: number; amount_rial?: number; duration_pct?: number; coupon_pct?: number | null; coupon?: string | null }
export async function quote(db: PoolClient, plan: string, months: number, coupon: string | null): Promise<Quote> {
  const q = (await db.query('SELECT public.billing_quote($1, $2, $3) AS q', [plan, months, coupon])).rows[0].q;
  return { ...q, list_rial: Number(q.list_rial ?? 0), amount_rial: Number(q.amount_rial ?? 0), duration_pct: Number(q.duration_pct ?? 0), coupon_pct: q.coupon_pct == null ? null : Number(q.coupon_pct) };
}

// ---- the app's operator (0119): prices, durations, discount codes ------------------------------------------
export interface OperatorState {
  plans: { key: string; name_fa: string; monthly_toman: number | null; active: boolean; support: Plan['support']; success_rate_pct: number | null; success_cap_multiple: number; floor_monthly_toman?: number | null; guarantee_days: number | null; guarantee_min_actions: number; guarantee_multiple: number }[];
  durations: { months: number; discount_pct: number; active: boolean }[];
  size_bands?: { key: string; name_fa: string; min_monthly_invoices: number; multiplier: number }[];
  lines_per_invoice?: number;
  industry_lines?: Record<string, number>;
  coupons: { code: string; percent_off: number; max_redemptions: number | null; redeemed: number; valid_until: string | null; months: number[] | null; active: boolean; note: string | null }[];
  stores: Record<string, number>; paid_30d_rial: number;
  payments: { created_at: string; store: string; months: number; list_amount_rial: number | null; amount_rial: number; coupon_code: string | null; status: string; ref_id: string | null; kind?: string }[];
  fees?: { id: string; store: string; plan_key: string; period_start: string | null; period_end: string | null; actual: number | null; baseline: number | null;
           target: number | null; achievement: number | null; fee_toman: number; status: string; waive_reason: string | null; computed_at: string }[];
}
export async function amOperator(db: PoolClient): Promise<boolean> {
  return (await db.query('SELECT public.am_operator() AS o')).rows[0].o === true;
}
export async function operatorState(db: PoolClient): Promise<OperatorState> {
  return (await db.query('SELECT public.operator_billing_state() AS s')).rows[0].s;
}
export async function operatorSetPlan(db: PoolClient, key: string, name: string, monthly: number | null, active: boolean) {
  await db.query('SELECT public.operator_set_plan($1, $2, $3, $4)', [key, name, monthly, active]);
}
export async function operatorSetPlanTerms(db: PoolClient, key: string, support: string, rate: number | null, cap: number | null) {
  await db.query('SELECT public.operator_set_plan_terms($1, $2, $3, $4)', [key, support, rate, cap]);
}
export async function operatorSetSizeBand(db: PoolClient, key: string, min: number, multiplier: number) {
  await db.query('SELECT public.operator_set_size_band($1, $2, $3)', [key, min, multiplier]);
}
export async function operatorSetLinesPerInvoice(db: PoolClient, lines: number) {
  await db.query('SELECT public.operator_set_lines_per_invoice($1)', [lines]);
}
export async function operatorSetIndustryLines(db: PoolClient, industry: string, lines: number) {
  await db.query('SELECT public.operator_set_industry_lines($1, $2)', [industry, lines]);
}
export async function operatorWaiveFee(db: PoolClient, fee: string, reason: string) {
  await db.query('SELECT public.operator_waive_fee($1, $2)', [fee, reason]);
}
export async function operatorSetDuration(db: PoolClient, months: number, discount: number, active: boolean) {
  await db.query('SELECT public.operator_set_duration($1, $2, $3)', [months, discount, active]);
}
export async function operatorSaveCoupon(db: PoolClient, c: { code: string; percent: number; max: number | null; validUntil: string | null; months: number[]; active: boolean; note: string }) {
  await db.query('SELECT public.operator_save_coupon($1, $2, $3, $4, $5, $6, $7)', [c.code, c.percent, c.max, c.validUntil, c.months, c.active, c.note]);
}

/** 0190: the goal guarantee — the operator's months, and each ended committed goal judged once (settled now if due). */
export interface GoalGuaranteeGrant { id: string; goal_id: string; committed: number; actual: number; status: 'reached' | 'granted' | 'noted' | 'not_eligible'; months: number; evidence: { period: [string, string]; decisions_late: number; reason: string }; created_at: string }
export async function settleGoalGuarantee(db: PoolClient, asOf: string): Promise<GoalGuaranteeGrant[]> {
  return (await db.query('SELECT public.goal_guarantee_settle($1::date) AS g', [asOf])).rows[0].g;
}
export async function goalGuaranteeMonths(db: PoolClient): Promise<number> {
  return Number((await db.query('SELECT months FROM public.billing_goal_guarantee')).rows[0]?.months ?? 0);
}
export interface GoalSettings { margin_pct: number; coverage: number; fail_pct: number; start_day: number; urgent_days: number; decision_days: number;
  /** 0196 */ gap_days: number; cash_over_pct: number; new_store_pct: number }
export interface GoalKpi { settings: GoalSettings; months: number; judged: number; reached: number; granted: number; not_eligible: number; behind: { store: string; target: number; pct: number; last_recovery: string | null }[] }
export async function operatorGoalKpi(db: PoolClient): Promise<GoalKpi> {
  return (await db.query('SELECT public.operator_goal_kpi() AS k', [])).rows[0].k;
}
export async function operatorSetGoalGuarantee(db: PoolClient, months: number) {
  await db.query('SELECT public.operator_set_goal_guarantee($1)', [months]);
}

export async function operatorSetGoalSettings(db: PoolClient, p: Partial<GoalSettings>) {
  await db.query('SELECT public.operator_set_goal_settings($1::jsonb)', [JSON.stringify(p)]);
}

/** 0195: the server's errors of the last hours, grouped (operator only). */
export interface AppError { fingerprint: string; kind: string; route: string; message: string; digest: string | null; count: number; first_seen: string; last_seen: string }
export async function operatorAppErrors(db: PoolClient, hours = 24): Promise<AppError[]> {
  return (await db.query('SELECT public.operator_app_errors($1) AS e', [hours])).rows[0].e;
}

/** 0198: the stores, as the operator sees them; a store made from /admin; its supporter; its trial. */
export interface OperatorStore {
  id: string; name: string; industry: string | null; city: string | null; status: string; created_at: string; is_demo: boolean;
  state: SubscriptionState['state']; ends_at: string | null; made_by_operator: 'trial' | 'managed' | null;
  owners: { phone: string | null; email: string | null }[] | null; support: { phone: string | null; name: string | null; enters_data: boolean } | null;
  members: number; invoices_30d: number; last_invoice: string | null;
}
export async function operatorStores(db: PoolClient, query: string | null): Promise<OperatorStore[]> {
  return (await db.query('SELECT public.operator_stores($1) AS l', [query])).rows[0].l;
}
export interface NewStore { idempotency_key: string; name: string; industry: string; city?: string; owner_phone?: string; owner_email?: string; billing: 'trial' | 'managed'; trial_days?: number; support_phone?: string }
export async function operatorCreateStore(db: PoolClient, p: NewStore): Promise<{ seller_id: string; created: boolean; owner_login?: string }> {
  return (await db.query('SELECT public.operator_create_store($1::jsonb) AS r', [JSON.stringify(p)])).rows[0].r;
}
export async function operatorSetSupport(db: PoolClient, sellerId: string, phone: string | null) {
  await db.query('SELECT public.operator_set_support($1, $2)', [sellerId, phone]);
}
export async function operatorExtendTrial(db: PoolClient, sellerId: string, days: number) {
  await db.query('SELECT public.operator_extend_trial($1, $2)', [sellerId, days]);
}
