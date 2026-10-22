import { api, asOfParam, page } from '@/lib/api';

/** GET /api/v1/analytics/forecast?as_of= — next purchase date, churn probability and CLV per customer (explainable rules, phase 1). */
export const GET = api(async ({ req, db }) => {
  const asOf = asOfParam(req);
  const { limit, offset } = page(req);
  const { rows } = await db.query(
    `SELECT customer_id, customer_code, segment, expected_next_purchase, churn_probability, clv, ipi_days, recency_days
       FROM public.customer_rfm_fast($1::date) ORDER BY churn_probability DESC NULLS LAST, customer_code LIMIT $2 OFFSET $3`,
    [asOf, limit, offset]);
  return { as_of: asOf, method: 'explainable rules: next = last + IPI; churn = clip(recency / (k·IPI) − 1, 0, 1)', customers: rows, limit, offset };
});
