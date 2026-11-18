import { api, asOfParam } from '@/lib/api';
import { getInventoryApiRows } from '@/modules/inventory';

/** GET /api/v1/analytics/inventory?as_of= — every product's velocity, cover and signals, with evidence. */
export const GET = api(async ({ req, db }) => {
  const asOf = asOfParam(req);
  const products = await getInventoryApiRows(db, asOf, 'all');
  return { as_of: asOf, products };
});
