import { api, ApiError, num, str, timestamp, withStatus } from '@/lib/api';
import { recordPrice } from '@/modules/competitors';

/** POST /api/v1/competitors/{id}/prices { price, availability?, observed_at?, origin?: manual|csv } — a price seen by hand or imported. */
export const POST = api(async ({ req, db, params, body }) => {
  const origin = str(body, 'origin', { max: 10 }) ?? 'manual';
  const availability = str(body, 'availability', { max: 20 }) ?? 'unknown';
  if (!['manual', 'csv'].includes(origin) || !['in_stock', 'out_of_stock', 'unknown'].includes(availability)) {
    throw new ApiError(422, 'invalid_request', 'origin یکی از manual و csv و availability یکی از in_stock، out_of_stock، unknown است.');
  }
  const r = await recordPrice(db, params.id, num(body, 'price', { required: true, min: 1 })!, availability, timestamp(body, 'observed_at'),
    origin as 'manual' | 'csv', `api:${req.headers.get('idempotency-key')}`);
  return withStatus(r.duplicate ? 200 : 201, { observation: r });
});
