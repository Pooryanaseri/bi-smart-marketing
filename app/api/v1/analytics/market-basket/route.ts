import { api, asOfParam } from '@/lib/api';

/** GET /api/v1/analytics/market-basket?as_of=&active= — association rules with support, confidence, lift and sample size. */
export const GET = api(async ({ req, db }) => {
  const asOf = asOfParam(req);
  const activeOnly = req.nextUrl.searchParams.get('active') !== 'false';
  const { rows } = await db.query(
    'SELECT * FROM public.market_basket_rules($1::date) WHERE NOT $2 OR is_active ORDER BY score DESC NULLS LAST', [asOf, activeOnly]);
  return { as_of: asOf, rules: rows };
});
