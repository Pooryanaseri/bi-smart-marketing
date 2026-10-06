import { api, asOfParam } from '@/lib/api';

/** GET /api/v1/inventory/velocity?as_of= — from inventory_intelligence, with the evidence of each signal. */
export const GET = api(async ({ req, db }) => {
  const asOf = asOfParam(req);
  const { rows } = await db.query(
    `SELECT product_id, sku, product_name, on_hand, units_sold_window, window_days, velocity, days_of_cover, days_no_sale,
            dead_ratio, trend, is_dead_stock, needs_restock, is_low_velocity, primary_signal, evidence
       FROM public.inventory_intelligence($1::date) WHERE true ORDER BY velocity DESC NULLS LAST, sku`, [asOf]);
  return { as_of: asOf, products: rows };
});
