import { api, asOfParam } from '@/lib/api';
import { getMarketBasketApiRows } from '@/modules/recommender';

/** GET /api/v1/analytics/market-basket?as_of=&active= — association rules with support, confidence, lift and sample size. */
export const GET = api(async ({ req, db }) => {
  const asOf = asOfParam(req);
  const activeOnly = req.nextUrl.searchParams.get('active') !== 'false';
  const rows = await getMarketBasketApiRows(db, asOf, activeOnly);
  return { as_of: asOf, rules: rows };
});
