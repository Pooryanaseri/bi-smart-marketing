import { api, asOfParam, page } from '@/lib/api';

/**
 * GET /api/v1/analytics/price-sensitivity?as_of=&band=&limit=&offset= — score 0-100, band, signals and suitable
 * incentives (PDF §8), and the margin guardrail each customer is under (0143): band «low» gets no automated discount or
 * credit anywhere (suggestions, campaigns, inquiry offers, birthday), only value-add.
 */
export const GET = api(async ({ req, db }) => {
  const asOf = asOfParam(req);
  const { limit, offset } = page(req);
  const band = req.nextUrl.searchParams.get('band');
  const { rows } = await db.query(
    `SELECT customer_id, orders, score, band, components, recommended_incentives, evidence,
            jsonb_build_object('automated_discount', band <> 'low', 'automated_credit', band <> 'low', 'route_to',
              CASE WHEN band = 'low' THEN '["vip_service", "new_product_notice", "bundle", "cross_sell"]'::jsonb END) AS guardrail
       FROM public.price_sensitivity($1::date)
      WHERE $2::text IS NULL OR band = $2 ORDER BY score DESC NULLS LAST, customer_id LIMIT $3 OFFSET $4`, [asOf, band, limit, offset]);
  return { as_of: asOf, customers: rows, limit, offset,
    guardrail: 'band low: no automated discount or wallet credit (campaigns exclude them as price_insensitive; the suggestion ladder routes them to a value-add message)' };
});
