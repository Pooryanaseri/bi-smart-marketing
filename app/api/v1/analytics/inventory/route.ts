import { api, asOfParam } from '@/lib/api';

/** GET /api/v1/analytics/inventory?as_of= — every product's velocity, cover and signals, with evidence. */
export const GET = api(async ({ req, db }) => {
  const asOf = asOfParam(req);
  const { rows } = await db.query('SELECT * FROM public.inventory_intelligence($1::date) ORDER BY sku', [asOf]);
  return { as_of: asOf, products: rows };
});
