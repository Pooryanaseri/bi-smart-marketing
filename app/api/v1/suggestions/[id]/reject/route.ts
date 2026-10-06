import { api, str } from '@/lib/api';

/** POST /api/v1/suggestions/{id}/reject { note } — owner only; a reason is required. */
export const POST = api(async ({ db, params, body }) => {
  const { rows } = await db.query('SELECT public.decide_suggestion($1, false, $2) AS r',
    [params.id, str(body, 'note', { required: true, max: 500 })]);
  return { result: rows[0].r };
}, { owner: true });
