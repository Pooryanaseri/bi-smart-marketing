import { api, asOfParam } from '@/lib/api';
import { getInventoryApiRows } from '@/modules/inventory';

/** GET /api/v1/inventory/dead-stock?as_of= — from inventory_intelligence, with the evidence of each signal. */
export const GET = api(async ({ req, db }) => {
  const asOf = asOfParam(req);
  const products = await getInventoryApiRows(db, asOf, 'dead-stock');
  return { as_of: asOf, products };
});
