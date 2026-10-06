import { api, ApiError, page } from '@/lib/api';
import { listPredictions, MODEL_KEYS, type ModelKey } from '@/modules/ml';

/** GET /api/v1/analytics/predictions?model=&min=&limit=&offset= — customers ranked by one model's latest stored prediction. */
export const GET = api(async ({ req, db }) => {
  const { limit, offset } = page(req);
  const model = (req.nextUrl.searchParams.get('model') ?? 'churn_logreg') as ModelKey;
  if (!MODEL_KEYS.includes(model)) throw new ApiError(422, 'invalid_request', `model یکی از ${MODEL_KEYS.join('، ')} است.`);
  const raw = req.nextUrl.searchParams.get('min');
  const min = raw === null ? 0 : Number(raw);
  if (!Number.isFinite(min) || min < 0) throw new ApiError(422, 'invalid_request', 'min باید عدد نامنفی باشد.');
  return { model, predictions: await listPredictions(db, model, { limit, offset, min }), limit, offset };
});
