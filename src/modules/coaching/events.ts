import type { PoolClient } from 'pg';
import type { Plan } from './index';

// Run only on a tenant-scoped connection. Count inclusive start, exclusive end in business time.
export async function countEvents(db: PoolClient, a: Plan) {
  const row = await db.query<{ n: number }>(
    `
   SELECT CASE $1::text
    WHEN 'contacts' THEN (SELECT count(*) FROM public.call_logs WHERE called_at>=p.start AND called_at<p.finish)
    WHEN 'addons' THEN (SELECT count(*) FROM public.till_addons WHERE created_at>=p.start AND created_at<p.finish)
    WHEN 'decisions' THEN (SELECT count(*) FROM public.insights WHERE decided_by=app.current_user_id() AND decided_at>=p.start AND decided_at<p.finish)
    ELSE 0 END::int n
   FROM (SELECT $2::timestamptz AS start,least(now(),app.day_start($3::date+1)) AS finish) p`,
    [a.counter, a.since, a.due],
  );
  return row.rows[0].n;
}
