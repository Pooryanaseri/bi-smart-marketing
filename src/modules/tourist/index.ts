import type { PoolClient } from 'pg';
import { isoToJalali } from '@/lib/jalali.mjs';

/**
 * «فصل گردشگری» (migration 0148): whether the store is in its tourist season (analytics_settings.tourist_peak_months
 * plus the Nowruz holidays), what tourists buy, what they buy together, and the products' names for price tags in
 * English and Arabic.
 */
export interface Favorite {
  product_id: string; name: string; name_en: string | null; name_ar: string | null; sku: string; price: number; unit_profit: number;
  on_hand: number | null; units: number; buyers: number; lift: number | null; basis: 'tourist_customers' | 'tourist_months';
}
export interface Pair { a_id: string; a_name: string; b_id: string; b_name: string; together: number; price: number; unit_profit: number; basis: Favorite['basis'] }

/** `seasonOnly`: the home card needs the lists only in season; out of it, just the flag (skips two heavy queries). */
export async function getTourist(db: PoolClient, asOf: string, { seasonOnly = false } = {}) {
  const cal = (await db.query('SELECT public.forecast_calendar_settings() AS c')).rows[0].c as { tourist_months: number[] };
  const { jm, jd } = isoToJalali(asOf);
  const inSeason = cal.tourist_months.includes(jm) || (jm === 1 && jd <= 13);
  if (seasonOnly && !inSeason) return { inSeason, months: cal.tourist_months, favorites: [] as Favorite[], pairs: [] as Pair[], basis: null };
  const favorites: Favorite[] = (await db.query('SELECT * FROM public.tourist_favorites($1::date)', [asOf])).rows.map((r) => ({
    ...r, price: Number(r.price), unit_profit: Number(r.unit_profit), units: Number(r.units), lift: r.lift == null ? null : Number(r.lift) }));
  const pairs: Pair[] = (await db.query('SELECT * FROM public.tourist_pairs($1::date)', [asOf])).rows.map((r) => ({
    ...r, price: Number(r.price), unit_profit: Number(r.unit_profit) }));
  return { inSeason, months: cal.tourist_months, favorites, pairs, basis: favorites[0]?.basis ?? pairs[0]?.basis ?? null };
}

/** The product's names for tags (owner or staff; RLS keeps it to the store's own products). Empty clears a name. */
export async function setProductNames(db: PoolClient, productId: string, en: string, ar: string) {
  const r = await db.query('UPDATE public.products SET name_en = nullif(btrim($2), \'\'), name_ar = nullif(btrim($3), \'\') WHERE id = $1', [productId, en, ar]);
  if (r.rowCount !== 1) throw new Error('کالا پیدا نشد.');
}
