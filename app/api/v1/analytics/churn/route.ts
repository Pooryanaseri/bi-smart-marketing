import { api, ApiError, page } from '@/lib/api';
import { listChurnPredictions } from '@/modules/ml';

/** GET /api/v1/analytics/churn?min_probability=&limit=&offset= — customers by stored churn probability (latest scored day), with explanation. */
export const GET = api(async ({ req, db }) => {
  const { limit, offset } = page(req);
  const raw = req.nextUrl.searchParams.get('min_probability');
  const min = raw === null ? 0 : Number(raw);
  if (!Number.isFinite(min) || min < 0 || min > 1) throw new ApiError(422, 'invalid_request', 'min_probability باید بین ۰ و ۱ باشد.');
  return { predictions: await listChurnPredictions(db, { limit, offset, minProbability: min }), limit, offset };
});
