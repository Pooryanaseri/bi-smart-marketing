import type { PoolClient } from 'pg';

/** The store's subscription (0116): app.subscription_state as JSON. */
export interface SubscriptionState {
  state: 'unmanaged' | 'trial' | 'active' | 'grace' | 'expired';
  plan?: string; trial_ends_at?: string; paid_until?: string | null; ends_at?: string; stops_at?: string;
}
export interface Plan { key: string; name_fa: string; monthly_toman: number }
export interface Payment { id: string; months: number; amount_rial: number; status: 'pending' | 'paid' | 'failed'; ref_id: string | null; created_at: string; paid_at: string | null }

export const STATE_FA: Record<SubscriptionState['state'], string> = {
  unmanaged: 'بدون اشتراک (مدیریت‌شده توسط ارائه‌دهنده)', trial: 'دوره رایگان', active: 'فعال', grace: 'تمام شده (مهلت پرداخت)', expired: 'متوقف',
};

export async function getSubscription(db: PoolClient): Promise<SubscriptionState> {
  return (await db.query('SELECT public.subscription_status() AS s')).rows[0].s;
}
export async function listPlans(db: PoolClient): Promise<Plan[]> {
  return (await db.query('SELECT key, name_fa, monthly_toman::float8 AS monthly_toman FROM public.billing_plans ORDER BY monthly_toman')).rows;
}
export async function listPayments(db: PoolClient): Promise<Payment[]> {
  return (await db.query(`SELECT id, months, amount_rial::float8 AS amount_rial, status, ref_id, created_at, paid_at
    FROM public.billing_payments ORDER BY created_at DESC LIMIT 20`)).rows;
}
export async function startPayment(db: PoolClient, plan: string, months: number, gateway: string, key: string, coupon: string | null = null) {
  return (await db.query('SELECT public.billing_start($1, $2, $3, $4, $5) AS r', [plan, months, gateway, key, coupon])).rows[0].r as
    { id: string; amount_rial: number; status: string; authority: string | null; months: number };
}
export async function setAuthority(db: PoolClient, id: string, authority: string | null) {
  await db.query('SELECT public.billing_set_authority($1, $2)', [id, authority]);
}

/** Lengths on sale and their discount (0119). */
export interface Duration { months: number; discount_pct: number }
export async function listDurations(db: PoolClient): Promise<Duration[]> {
  return (await db.query('SELECT months, discount_pct::float8 AS discount_pct FROM public.billing_durations ORDER BY months')).rows;
}
/** What the store would pay: the same computation as billing_start. */
export interface Quote { ok: boolean; reason?: 'plan' | 'months' | 'coupon'; list_rial?: number; amount_rial?: number; duration_pct?: number; coupon_pct?: number | null; coupon?: string | null }
export async function quote(db: PoolClient, plan: string, months: number, coupon: string | null): Promise<Quote> {
  const q = (await db.query('SELECT public.billing_quote($1, $2, $3) AS q', [plan, months, coupon])).rows[0].q;
  return { ...q, list_rial: Number(q.list_rial ?? 0), amount_rial: Number(q.amount_rial ?? 0), duration_pct: Number(q.duration_pct ?? 0), coupon_pct: q.coupon_pct == null ? null : Number(q.coupon_pct) };
}

// ---- the app's operator (0119): prices, durations, discount codes ------------------------------------------
export interface OperatorState {
  plans: { key: string; name_fa: string; monthly_toman: number | null; active: boolean; guarantee_days: number | null; guarantee_min_actions: number; guarantee_multiple: number }[];
  durations: { months: number; discount_pct: number; active: boolean }[];
  coupons: { code: string; percent_off: number; max_redemptions: number | null; redeemed: number; valid_until: string | null; months: number[] | null; active: boolean; note: string | null }[];
  stores: Record<string, number>; paid_30d_rial: number;
  payments: { created_at: string; store: string; months: number; list_amount_rial: number | null; amount_rial: number; coupon_code: string | null; status: string; ref_id: string | null }[];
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
export async function operatorSetDuration(db: PoolClient, months: number, discount: number, active: boolean) {
  await db.query('SELECT public.operator_set_duration($1, $2, $3)', [months, discount, active]);
}
export async function operatorSaveCoupon(db: PoolClient, c: { code: string; percent: number; max: number | null; validUntil: string | null; months: number[]; active: boolean; note: string }) {
  await db.query('SELECT public.operator_save_coupon($1, $2, $3, $4, $5, $6, $7)', [c.code, c.percent, c.max, c.validUntil, c.months, c.active, c.note]);
}

/** «اپ خرجش را درآورد؟» (0139): measured incremental profit next to the operator's price. */
export interface ValueReport { plan: string | null; price_month: number | null; profit_30: number; measured_30: number; cost_30: number; profit_90: number; measured_90: number; multiple_30: number | null }
export async function getValueReport(db: PoolClient): Promise<ValueReport> {
  const r = (await db.query('SELECT public.value_report() AS r')).rows[0].r;
  return { ...r, price_month: r.price_month == null ? null : Number(r.price_month), profit_30: Number(r.profit_30), cost_30: Number(r.cost_30),
    profit_90: Number(r.profit_90), multiple_30: r.multiple_30 == null ? null : Number(r.multiple_30) };
}
/** The money-back guarantee on the operator's terms (0139). */
export interface GuaranteeStatus {
  state: 'off' | 'not_paid' | 'running' | 'met' | 'eligible' | 'too_few_actions' | 'claimed' | 'expired';
  days?: number; min_actions?: number; multiple?: number; window_start?: string; window_end?: string; paid?: number; months?: number;
  needed?: number; value?: number; actions?: number; claimed_months?: number | null; claimed_at?: string | null;
}
export async function getGuarantee(db: PoolClient): Promise<GuaranteeStatus> {
  return (await db.query('SELECT public.guarantee_status() AS g')).rows[0].g;
}
export async function claimGuarantee(db: PoolClient): Promise<{ claimed: boolean; months?: number }> {
  return (await db.query('SELECT public.claim_guarantee() AS r')).rows[0].r;
}
export async function operatorSetGuarantee(db: PoolClient, key: string, days: number | null, minActions: number, multiple: number) {
  await db.query('SELECT public.operator_set_guarantee($1, $2, $3, $4)', [key, days, minActions, multiple]);
}
