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
export async function startPayment(db: PoolClient, plan: string, months: number, gateway: string, key: string) {
  return (await db.query('SELECT public.billing_start($1, $2, $3, $4) AS r', [plan, months, gateway, key])).rows[0].r as
    { id: string; amount_rial: number; status: string; authority: string | null; months: number };
}
export async function setAuthority(db: PoolClient, id: string, authority: string | null) {
  await db.query('SELECT public.billing_set_authority($1, $2)', [id, authority]);
}
