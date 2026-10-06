import { api, found } from '@/lib/api';

/** GET /api/v1/campaigns/{id}/results — incremental effect vs control; organic purchases are not credited (prohibition 10). */
export const GET = api(async ({ db, params }) => {
  found((await db.query('SELECT id FROM public.campaigns WHERE id = $1', [params.id])).rows[0]);
  const o = (await db.query(
    "SELECT outcome, measured_at, evidence FROM public.action_outcome_logs WHERE action_type = 'campaign' AND action_id = $1", [params.id])).rows[0];
  return { measured: Boolean(o), result: o ?? null };
});
