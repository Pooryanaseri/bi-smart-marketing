import { api, asOfParam } from '@/lib/api';
import { getInventoryApiRows } from '@/modules/inventory';

/** GET /api/v1/inventory/restock-alerts?as_of= — from inventory_intelligence, with the evidence of each signal. */
export const GET = api(async ({ req, db }) => {
  const asOf = asOfParam(req);
  const products = await getInventoryApiRows(db, asOf, 'restock-alerts');
  return { as_of: asOf, products };
});
