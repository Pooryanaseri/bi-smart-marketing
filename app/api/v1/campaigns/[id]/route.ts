import { api, found } from '@/lib/api';

/** GET /api/v1/campaigns/{id} — definition, risk assessment, approval and send counters. */
export const GET = api(async ({ db, params }) => {
  const c = found((await db.query(
    `SELECT c.*, (SELECT jsonb_object_agg(status, n) FROM (SELECT status, count(*) n FROM public.campaign_logs l
                                                            WHERE l.campaign_id = c.id GROUP BY status) x) AS messages
       FROM public.campaigns c WHERE c.id = $1`, [params.id])).rows[0]);
  return { campaign: c };
});
