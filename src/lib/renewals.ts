import type { PoolClient } from 'pg';

// The web release and the database migration are deployed separately.
export async function renewalRequests(db: PoolClient, admin = false) {
  const { rows } = await db.query("SELECT to_regclass('public.renewal_requests') IS NOT NULL AS installed");
  if (!rows[0].installed) return null;
  const filter = admin ? '' : ' WHERE seller_id = app.current_seller_id()';
  return (await db.query<{seller_id:string;months:number;requested_at:Date}>(
    'SELECT seller_id, months, requested_at FROM public.renewal_requests' + filter + ' ORDER BY requested_at',
  )).rows;
}
