import { api, str, uuidBody, withStatus } from '@/lib/api';
import { getTracked, trackProduct } from '@/modules/competitors';

/** GET /api/v1/competitors/tracked-products — tracked competitor offers with their latest price. */
export const GET = api(async ({ db }) => ({ tracked_products: await getTracked(db) }));

/**
 * POST /api/v1/competitors/tracked-products { product_id, competitor_name, source?, source_url?, competitor_product_identifier? }
 * (PDF §20). source defaults to manual; a URL must be https without credentials.
 */
export const POST = api(async ({ db, body }) => {
  const r = await trackProduct(db, uuidBody(body, 'product_id')!, str(body, 'competitor_name', { required: true, max: 120 })!,
    str(body, 'source', { max: 31 }) ?? 'manual', str(body, 'source_url', { max: 500 }), str(body, 'competitor_product_identifier', { max: 120 }));
  return withStatus(r.duplicate ? 200 : 201, { tracking: r });
});
