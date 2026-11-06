import { api, found } from '@/lib/api';
import { getChurnPrediction } from '@/modules/ml';

/** GET /api/v1/customers/{id}/churn — the latest stored churn prediction (model or rule fallback) with its explanation. */
export const GET = api(async ({ db, params }) => ({ churn: found(await getChurnPrediction(db, params.id), 'پیش‌بینی رفتن مشتری برای این مشتری ثبت نشده است.') }));
