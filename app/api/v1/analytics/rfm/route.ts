import { api, asOfParam, page } from '@/lib/api';

/** GET /api/v1/analytics/rfm?as_of=&segment=&limit=&offset= */
export const GET = api(async ({ req, db }) => {
  const asOf = asOfParam(req);
  const { limit, offset } = page(req);
  const segment = req.nextUrl.searchParams.get('segment');
  const { rows } = await db.query(
    `SELECT customer_id, customer_code, recency_days, frequency, monetary, net_profit, aov, r_score, f_score, m_score, segment, evidence
       FROM public.customer_rfm_fast($1::date) WHERE $2::text IS NULL OR segment = $2 ORDER BY customer_code LIMIT $3 OFFSET $4`,
    [asOf, segment, limit, offset]);
  return { as_of: asOf, customers: rows, limit, offset };
});
