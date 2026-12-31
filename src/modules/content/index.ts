import type { PoolClient } from 'pg';
import { buildOffer, buildWeekPlan, pickBonus, type Offer } from '@/lib/offer.mjs';
import { getBundleCandidates } from '@/modules/recommender/bundles';
import { storyText } from '@/modules/gifts';
import { toman } from '@/lib/explain.mjs';
import { faDate } from '@/lib/format';
import { heatmap } from '@/lib/heatmap.mjs';

/**
 * «پیشنهاد و محتوای هفته» (L3): up to three irresistible offers built from the store's own basket analysis (GR-06
 * discounts, a cheap bonus, the owner's real guarantee), and 5–7 ready posts for the week from real facts.
 */
export interface OfferCard extends Offer { antecedentId: string; consequentId: string; anchorName: string; companionName: string; dead: boolean }
export interface ContentView { offers: OfferCard[]; plan: { day: string; title: string; why: string; text: string }[] }

const n = (v: unknown) => Number(v) || 0;

export async function getContent(db: PoolClient, asOf: string, store: string, guaranteeDays: number | null, baseUrl: string): Promise<ContentView> {
  const cands = (await getBundleCandidates(db, asOf)).filter((c) => n(c.consequent_unit_profit) > 0);
  const products = (await db.query(`SELECT p.id, p.name, p.sale_price::float8 AS price, p.cost_price::float8 AS cost,
      (SELECT sum(e.quantity)::int FROM public.inventory_events e WHERE e.seller_id = p.seller_id AND e.product_id = p.id) AS "onHand"
    FROM public.products p WHERE p.is_active`)).rows as { id: string; name: string; price: number; cost: number; onHand: number | null }[];

  const built = cands.map((c) => {
    const companion = { id: c.consequent_product_id, name: c.consequent_name, price: n(c.consequent_price), discountPct: n(c.recommended_discount_pct),
      unitProfit: n(c.consequent_unit_profit), dead: Boolean(c.consequent_dead_stock) };
    const bonus = pickBonus(products, [c.antecedent_product_id, c.consequent_product_id], 0.3 * companion.unitProfit);
    const o = buildOffer({ anchor: { id: c.antecedent_product_id, name: c.antecedent_name, price: n(c.antecedent_price) }, companion, bonus, guaranteeDays, store });
    return { ...o, antecedentId: c.antecedent_product_id, consequentId: c.consequent_product_id, anchorName: c.antecedent_name,
      companionName: c.consequent_name, dead: companion.dead, rank: (companion.dead ? 1e12 : 0) + n(c.antecedent_orders_per_week) * o.extraProfit };
  }).filter((o) => o.ok).sort((a, b) => b.rank - a.rank);
  const seen = new Set<string>();
  const offers = built.filter((o) => (seen.has(o.antecedentId) ? false : (seen.add(o.antecedentId), true))).slice(0, 3)
    .map(({ rank, ...o }) => { void rank; return o; });

  // real facts for the week (each optional)
  const q1 = async <T>(sql: string, params: unknown[] = []) => (await db.query(sql, params)).rows[0] as T | undefined;
  const best = await q1<{ name: string; buyers: number }>(`SELECT p.name, count(DISTINCT i.id)::int AS buyers FROM public.invoice_items it
      JOIN public.v_valid_invoices i ON i.seller_id = it.seller_id AND i.id = it.invoice_id AND i.status = 'completed'
      JOIN public.products p ON p.seller_id = it.seller_id AND p.id = it.product_id
     WHERE i.purchased_at >= app.day_start($1::date) - interval '6 days' AND i.purchased_at < app.day_start($1::date + 1)
     GROUP BY p.name ORDER BY 2 DESC LIMIT 1`, [asOf]);
  const fresh = (await db.query(`SELECT name FROM public.products WHERE is_active AND created_at >= app.day_start($1::date) - interval '14 days'
      AND created_at < app.day_start($1::date + 1) ORDER BY created_at DESC LIMIT 4`, [asOf])).rows.map((r) => r.name as string);
  const quote = await q1<{ comment: string }>(`SELECT comment FROM public.feedback_requests WHERE score = 5 AND comment IS NOT NULL
      AND char_length(comment) BETWEEN 10 AND 160 AND answered_at >= now() - interval '60 days' ORDER BY answered_at DESC LIMIT 1`);
  const occ = await q1<{ title: string; event_date: string; days: number }>(`SELECT title, event_date::text, (event_date - $1::date) AS days
      FROM public.events_calendar WHERE event_date > $1::date AND event_date <= $1::date + 14 ORDER BY event_date LIMIT 1`, [asOf]);
  const gift = await q1<{ code: string; gift_amount: string; gift_days: number }>(
    "SELECT code, gift_amount, gift_days FROM public.gift_links WHERE kind = 'story' AND active ORDER BY created_at DESC LIMIT 1");
  const fav = await q1<{ category: string; buyers: number }>(`SELECT pc.name AS category, count(DISTINCT i.customer_id)::int AS buyers
      FROM public.invoice_items it JOIN public.v_valid_invoices i ON i.seller_id = it.seller_id AND i.id = it.invoice_id AND i.status = 'completed'
      JOIN public.products p ON p.seller_id = it.seller_id AND p.id = it.product_id
      JOIN public.product_categories pc ON pc.seller_id = p.seller_id AND pc.id = p.category_id
     WHERE i.purchased_at >= app.day_start($1::date) - interval '29 days' AND i.purchased_at < app.day_start($1::date + 1)
     GROUP BY pc.name ORDER BY 2 DESC LIMIT 1`, [asOf]);

  const plan = buildWeekPlan({
    store, bestseller: best ?? null, newArrivals: fresh, offerText: offers[0]?.text ?? null, quote: quote?.comment ?? null,
    occasion: occ ? { title: occ.title, date: faDate(occ.event_date), daysAway: n(occ.days) } : null,
    giftText: gift ? storyText(store, toman(n(gift.gift_amount)), gift.gift_days, `${baseUrl}/g/${gift.code}`) : null,
    favourite: fav ?? null,
  });
  return { offers, plan };
}

/** «کپشن کالا»: the active products to pick from, and for the picked one the real facts its caption is built from. */
export async function getCaptionInput(db: PoolClient, asOf: string, productId: string | null) {
  const products = (await db.query<{ id: string; name: string }>('SELECT id, name FROM public.products WHERE is_active ORDER BY name LIMIT 500')).rows;
  if (!productId || !products.some((x) => x.id === productId)) return { products, product: null, slot: null };
  const product = (await db.query(`SELECT p.name, p.sale_price::float8 AS price, pc.name AS category,
      (SELECT count(DISTINCT i.id)::int FROM public.invoice_items it
         JOIN public.v_valid_invoices i ON i.seller_id = it.seller_id AND i.id = it.invoice_id AND i.status = 'completed'
        WHERE it.product_id = p.id AND i.purchased_at >= app.day_start($2::date - 29) AND i.purchased_at < app.day_start($2::date + 1)) AS "buyers30",
      (SELECT sum(e.quantity)::int FROM public.inventory_events e WHERE e.seller_id = p.seller_id AND e.product_id = p.id) AS "onHand"
    FROM public.products p LEFT JOIN public.product_categories pc ON pc.seller_id = p.seller_id AND pc.id = p.category_id
   WHERE p.id = $1`, [productId, asOf])).rows[0];
  const h = heatmap((await db.query('SELECT public.sales_heatmap($1::date, 90) AS h', [asOf])).rows[0].h);
  return { products, product, slot: h.best[0] && h.best[0].profit > 0 ? { day: h.best[0].day, hour: h.best[0].hour } : null };
}
