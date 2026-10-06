import { api } from '@/lib/api';
import { getPredictions } from '@/modules/ml';

/** GET /api/v1/customers/{id}/predictions — the latest prediction of each model (churn, next purchase, CLV) with its explanation. */
export const GET = api(async ({ db, params }) => ({ predictions: await getPredictions(db, params.id) }));
