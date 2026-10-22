import { api, asOfParam } from '@/lib/api';

/** GET /api/v1/analytics/segments?as_of= — size, value and contactability of each segment. */
export const GET = api(async ({ req, db }) => {
  const asOf = asOfParam(req);
  const { rows } = await db.query(
    `SELECT segment, count(*)::int AS customers, round(sum(monetary), 0) AS monetary, round(sum(net_profit), 0) AS net_profit,
            round(avg(recency_days), 1) AS avg_recency_days, count(*) FILTER (WHERE marketing_consent)::int AS contactable
       FROM public.customer_rfm_fast($1::date) GROUP BY segment ORDER BY customers DESC`, [asOf]);
  return { as_of: asOf, segments: rows };
});
