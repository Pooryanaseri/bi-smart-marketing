import type { PoolClient } from 'pg';
import type { TenantClaims } from '@/lib/auth';

/** «میز پشتیبان» (0187): the supporter's stores and each store's tasks, made in the database from the store's data. */
export interface SupportTask {
  key: string; kind: 'daily' | 'weekly'; priority: number; title: string; why: string; action: string; link: string; period: string;
  done: { at: string; minutes: number | null; note: string | null; period: string } | null;
}
export interface SupportTasks { as_of: string; week: string; full: boolean; tasks: SupportTask[] }
export interface SupportStore { seller_id: string; name: string; current: boolean }

export async function mySupportStores(db: PoolClient): Promise<SupportStore[]> {
  return (await db.query('SELECT seller_id, name, current FROM public.my_support_stores()')).rows;
}
export async function supportTasks(db: PoolClient, asOf: string): Promise<SupportTasks> {
  return (await db.query('SELECT public.support_tasks($1::date) AS r', [asOf])).rows[0].r;
}
export async function supportTaskDone(db: PoolClient, key: string, period: string, minutes: number | null, note: string) {
  await db.query('SELECT public.support_task_done($1, $2::date, $3, $4)', [key, period, minutes, note]);
}
export async function supportWeekSummary(db: PoolClient, asOf: string): Promise<{ week: string; tasks: number; minutes: number }> {
  const r = (await db.query('SELECT public.support_week_summary($1::date) AS r', [asOf])).rows[0].r;
  return { week: r.week, tasks: Number(r.tasks), minutes: Number(r.minutes) };
}
export async function switchStore(db: PoolClient, seller: string) {
  await db.query('SELECT public.switch_store($1)', [seller]);
}

/** The supporter's claims for one of the supporter's stores; the database checks the membership (never trusted here). */
export function claimsFor(claims: TenantClaims, seller: string): TenantClaims {
  return { ...claims, seller_id: seller, seller_role: 'support' };
}
