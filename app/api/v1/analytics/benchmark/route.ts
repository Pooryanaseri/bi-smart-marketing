import { api, asOfParam } from '@/lib/api';

/** GET /api/v1/analytics/benchmark?as_of= — anonymous peer averages; hidden below 5 sellers. */
export const GET = api(async ({ req, db }) => {
  const asOf = asOfParam(req);
  const { rows } = await db.query('SELECT public.my_benchmark($1::date) AS b', [asOf]);
  return { as_of: asOf, benchmark: rows[0].b };
});
