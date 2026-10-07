import { api, ApiError, asOfParam } from '@/lib/api';
import { DIMENSIONS, type Dimension, getExpectationVsRealized, getUplift } from '@/modules/uplift';

/** GET /api/v1/analytics/uplift?dimension=&as_of= — uplift per stratum (treatment vs control, pooled within campaigns, 95% CI) and expectation vs realized. */
export const GET = api(async ({ req, db }) => {
  const asOf = asOfParam(req);
  const dimension = req.nextUrl.searchParams.get('dimension') ?? 'overall';
  if (![...DIMENSIONS, 'incentive_any'].includes(dimension)) {
    throw new ApiError(422, 'invalid_request', `dimension یکی از ${DIMENSIONS.join('، ')} است.`);
  }
  return { as_of: asOf, dimension, strata: await getUplift(db, asOf, dimension as Dimension), expectation_vs_realized: await getExpectationVsRealized(db, asOf) };
});
