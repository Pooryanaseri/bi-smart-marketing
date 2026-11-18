import { api, asOfParam } from '@/lib/api';
import { getBenchmark } from '@/modules/profitability';

/** GET /api/v1/analytics/benchmark?as_of= — anonymous peer averages; hidden below 5 sellers. */
export const GET = api(async ({ req, db }) => {
  const asOf = asOfParam(req);
  const benchmark = await getBenchmark(db, asOf);
  return { as_of: asOf, benchmark };
});
