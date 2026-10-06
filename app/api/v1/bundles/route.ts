import { api, ApiError, asOfParam, num, uuidBody, withStatus } from '@/lib/api';
import { getBundleOffers, proposeBundle } from '@/modules/recommender/bundles';

/** GET /api/v1/bundles — the seller's bundle offers. */
export const GET = api(async ({ db }) => ({ bundles: await getBundleOffers(db) }));

/**
 * POST /api/v1/bundles { antecedent_product_id, consequent_product_id, discount_pct } — a member proposes; the pair must be
 * recommendable and a discount profitable at the uplift cap (GR-06, in SQL); the Idempotency-Key is the offer key.
 */
export const POST = api(async ({ req, db, body }) => {
  const pct = num(body, 'discount_pct', { min: 0, max: 100 }) ?? 0;
  const key = req.headers.get('idempotency-key');
  if (!key) throw new ApiError(400, 'idempotency_key_required', 'Idempotency-Key لازم است.');
  const r = await proposeBundle(db, asOfParam(req), uuidBody(body, 'antecedent_product_id')!, uuidBody(body, 'consequent_product_id')!, pct, `api:${key}`);
  return withStatus(r.duplicate ? 200 : 201, { bundle: r });
});
