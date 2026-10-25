import type { PoolClient } from 'pg';

/** The products page (0123): the list with stock and recent sales; owner-only create/update. */
export interface ProductRow {
  id: string; sku: string; name: string; category: string | null; sale_price: number; cost_price: number | null; is_active: boolean;
  on_hand: number; sold_30d: number; last_sold_at: string | null; reorder_point: number | null; target_stock: number | null;
}

export async function listProducts(db: PoolClient, q: string | null, includeInactive: boolean): Promise<ProductRow[]> {
  return (await db.query(`SELECT id, sku, name, category, sale_price::float8 AS sale_price, cost_price::float8 AS cost_price, is_active,
      on_hand, sold_30d, last_sold_at, reorder_point, target_stock FROM public.product_list($1, $2)`, [q, includeInactive])).rows;
}
export async function listCategories(db: PoolClient): Promise<string[]> {
  return (await db.query('SELECT name FROM public.product_categories ORDER BY name LIMIT 300')).rows.map((r) => r.name);
}
export async function saveProduct(db: PoolClient, id: string | null, p: Record<string, unknown>): Promise<string> {
  return (await db.query('SELECT public.product_save($1, $2) AS id', [id, JSON.stringify(p)])).rows[0].id;
}
