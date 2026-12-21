import type { PoolClient } from 'pg';
export const UUID = /^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/i;

export async function visitChange(db: PoolClient, op: 'enter'|'return'|'logout', seller: string|null = null, required = false): Promise<string|null> {
  const installed = (await db.query("SELECT to_regprocedure('public.kimia_store_visit(text,uuid)') IS NOT NULL AS ready")).rows[0].ready;
  if (!installed) {
    if (required) throw new Error('ابتدا به‌روزرسانی پایگاه دادهٔ پایش کسب‌وکار را نصب کنید.');
    return null;
  }
  return (await db.query<{ id: string|null }>('SELECT public.kimia_store_visit($1,$2) AS id',[op,seller])).rows[0].id;
}

export type Visit = {id:string; actor:string; name:string; kind:'admin'|'lead'|'support'; store:string; entered_at:string; ended_at:string|null; reason:'switch'|'return'|'logout'|null; state:'open'|'closed'|'expired'};
export async function visitHistory(db: PoolClient): Promise<Visit[]|null> {
  if (!(await db.query("SELECT to_regprocedure('public.kimia_store_visit_history()') IS NOT NULL AS ready")).rows[0].ready) return null;
  return (await db.query<{ visits:Visit[] }>('SELECT public.kimia_store_visit_history() AS visits')).rows[0].visits;
}
