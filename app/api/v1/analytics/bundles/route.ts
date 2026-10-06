import { api, asOfParam } from '@/lib/api';
import { getBundleCandidates, getBundlePerformance, getCategoryRules, getSignificantRules } from '@/modules/recommender/bundles';

/**
 * GET /api/v1/analytics/bundles?as_of= — rules with Fisher p, BH q, lift interval and stability; category rules;
 * bundle candidates with the discount ladder (break-even uplift, ΔNetProfit at the cap); performance of approved bundles.
 */
export const GET = api(async ({ req, db }) => {
  const asOf = asOfParam(req);
  return { as_of: asOf, rules: await getSignificantRules(db, asOf), category_rules: await getCategoryRules(db, asOf),
           candidates: await getBundleCandidates(db, asOf), performance: await getBundlePerformance(db, asOf) };
});
