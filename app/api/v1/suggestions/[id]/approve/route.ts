import { api, str } from '@/lib/api';

/** POST /api/v1/suggestions/{id}/approve { note? } — owner only (GR-07, enforced in SQL). */
export const POST = api(async ({ db, params, body }) => {
  const { rows } = await db.query('SELECT public.decide_suggestion($1, true, $2) AS r', [params.id, str(body, 'note', { max: 500 })]);
  return { result: rows[0].r };
}, { owner: true });
