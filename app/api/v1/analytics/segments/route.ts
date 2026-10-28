import { api, ApiError, asOfParam, page } from '@/lib/api';

const MARKET = ['local', 'tourist', 'wholesaler', 'unclassified'];

/**
 * GET /api/v1/analytics/segments?as_of=&market=&limit=&offset= — size, value and contactability of each RFM segment,
 * and of each market segment (local / tourist / wholesaler, 0142; the nightly result). With market=, the customers of
 * that market segment with the evidence of their classification (GR-09).
 */
export const GET = api(async ({ req, db }) => {
  const asOf = asOfParam(req);
  const market = req.nextUrl.searchParams.get('market');
  if (market !== null && !MARKET.includes(market)) throw new ApiError(422, 'invalid_request', `market یکی از ${MARKET.join('، ')} است.`);
  const { rows } = await db.query(
    `SELECT segment, count(*)::int AS customers, round(sum(monetary), 0) AS monetary, round(sum(net_profit), 0) AS net_profit,
            round(avg(recency_days), 1) AS avg_recency_days, count(*) FILTER (WHERE marketing_consent)::int AS contactable
       FROM public.customer_rfm_fast($1::date) GROUP BY segment ORDER BY customers DESC`, [asOf]);
  const ms = await db.query(
    `SELECT m.market_segment, count(*)::int AS customers, count(*) FILTER (WHERE m.confidence = 'high')::int AS high_confidence,
            round(sum(r.monetary), 0) AS monetary, round(sum(r.net_profit), 0) AS net_profit,
            count(*) FILTER (WHERE r.marketing_consent)::int AS contactable, max(m.as_of)::text AS classified_as_of
       FROM public.customer_market_segments m
       LEFT JOIN public.customer_rfm_fast($1::date) r ON r.customer_id = m.customer_id
      GROUP BY m.market_segment ORDER BY customers DESC`, [asOf]);
  let customers;
  if (market) {
    const { limit, offset } = page(req);
    customers = (await db.query(
      `SELECT m.customer_id, c.code, m.market_segment, m.confidence, m.evidence, m.as_of::text
         FROM public.customer_market_segments m JOIN public.customers c ON c.seller_id = m.seller_id AND c.id = m.customer_id
        WHERE m.market_segment = $1 ORDER BY m.confidence, m.customer_id LIMIT $2 OFFSET $3`, [market, limit, offset])).rows;
  }
  return { as_of: asOf, segments: rows, market_segments: ms.rows, ...(market ? { market, customers } : {}) };
});
