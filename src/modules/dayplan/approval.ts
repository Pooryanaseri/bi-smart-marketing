import type { PoolClient } from 'pg';

/** The caller owns a tenant transaction. The lock covers all side effects up to commit. */
export async function approveDayOnce(db: PoolClient, asOf: string, approve: () => Promise<void>) {
  await db.query("SELECT pg_advisory_xact_lock(hashtextextended('day-plan:' || app.current_seller_id()::text || ':' || $1::date::text, 0))", [asOf]);
  if ((await db.query('SELECT 1 FROM public.day_plans WHERE day = $1::date', [asOf])).rowCount) return;
  await approve();
}
