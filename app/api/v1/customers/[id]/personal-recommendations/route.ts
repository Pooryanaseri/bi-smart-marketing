import { api, asOfParam } from '@/lib/api';

/**
 * GET /api/v1/customers/{id}/personal-recommendations?as_of= — products similar to what the customer bought
 * (item-item cosine over buyers, migration 0048), not yet bought, active and in stock, each with its reason;
 * validated says whether the method beat "best sellers" in the latest offline test.
 */
export const GET = api(async ({ req, db, params }) => {
  const { rows } = await db.query('SELECT * FROM public.personal_recommendations($1, $2::date, 5)', [params.id, asOfParam(req)]);
  const ev = (await db.query('SELECT as_of::text, metrics, validated FROM public.recommendation_evaluations ORDER BY as_of DESC LIMIT 1')).rows[0] ?? null;
  return { recommendations: rows, evaluation: ev };
});
