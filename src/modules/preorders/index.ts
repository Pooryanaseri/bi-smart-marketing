import type { PoolClient } from 'pg';

/** «پیش‌فروش» (migration 0135): items offered for reservation before they are bought; the rules are in SQL. */
export interface PreorderRow {
  id: string; code: string; title: string; price: number; arrival_date: string; cap: number | null; active: boolean; category: string | null;
  created_at: string; reserved: number; people: number; audience: number;
  list: { phone: string; name: string | null; quantity: number; consent: boolean; customer: string | null }[];
}
export async function getPreorders(db: PoolClient): Promise<PreorderRow[]> {
  return ((await db.query('SELECT public.preorder_report() AS r')).rows[0].r as PreorderRow[]).map((p) => ({ ...p, price: Number(p.price) }));
}
export async function getCategories(db: PoolClient): Promise<{ id: string; name: string }[]> {
  return (await db.query('SELECT id, name FROM public.product_categories ORDER BY name')).rows;
}
export async function createPreorder(db: PoolClient, p: { title: string; description: string | null; price: number; arrival: string; cap: number | null; category: string | null; key: string }) {
  return (await db.query('SELECT public.create_preorder($1, $2, $3, $4::date, $5, $6, $7) AS r',
    [p.title, p.description, p.price, p.arrival, p.cap, p.category, p.key])).rows[0].r as { id: string; code: string };
}
export async function setPreorderActive(db: PoolClient, id: string, active: boolean) {
  await db.query('SELECT public.set_preorder_active($1, $2)', [id, active]);
}
export async function notifyPreorder(db: PoolClient, id: string, url: string) {
  return (await db.query('SELECT public.preorder_notify($1, $2) AS r', [id, url])).rows[0].r as { campaign_id: string; duplicate: boolean; customers?: number };
}
/** Text for a story or post: the item, the price, when it arrives; no deadline, no scarcity (GR-05). */
export function preorderText(store: string, title: string, price: string, arrival: string, url: string): string {
  return `📦 ${store} قرار است «${title}» را بیاورد.\nقیمت: ${price} · رسیدن: حدود ${arrival}\nاگر می‌خواهید، رزرو کنید (بدون پیش‌پرداخت):\n${url}`;
}
