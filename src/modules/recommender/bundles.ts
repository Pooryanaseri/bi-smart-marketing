import type { PoolClient } from 'pg';

/** Advanced market basket and bundles (migration 0035, PDF §7). Statistics and the GR-06 / GR-07 gates live in SQL. */
export const BUNDLE_STATUS_FA: Record<string, string> = { proposed: 'در انتظار تأیید مالک', approved: 'فعال', rejected: 'ردشده', retired: 'پایان‌یافته' };

export const getSignificantRules = async (db: PoolClient, asOf: string) =>
  (await db.query('SELECT * FROM public.basket_rule_significance($1::date)', [asOf])).rows;
export const getCategoryRules = async (db: PoolClient, asOf: string) =>
  (await db.query('SELECT * FROM public.category_basket_rules($1::date)', [asOf])).rows;
export const getBundleCandidates = async (db: PoolClient, asOf: string) =>
  (await db.query('SELECT * FROM public.bundle_candidates($1::date)', [asOf])).rows;
export const getBundlePerformance = async (db: PoolClient, asOf: string) =>
  (await db.query('SELECT * FROM public.bundle_performance($1::date)', [asOf])).rows;

export async function getBundleOffers(db: PoolClient) {
  return (await db.query(
    `SELECT b.id, b.antecedent_product_id, b.consequent_product_id, pa.sku AS antecedent_sku, pa.name AS antecedent_name,
            pb.sku AS consequent_sku, pb.name AS consequent_name, b.discount_pct::float8 AS discount_pct, b.status, b.evidence,
            b.decision_note, b.decided_at, b.retired_at, b.created_at
       FROM public.bundle_offers b
       JOIN public.products pa ON pa.seller_id = b.seller_id AND pa.id = b.antecedent_product_id
       JOIN public.products pb ON pb.seller_id = b.seller_id AND pb.id = b.consequent_product_id
      ORDER BY b.created_at DESC LIMIT 100`)).rows;
}

export async function proposeBundle(db: PoolClient, asOf: string, antecedent: string, consequent: string, discountPct: number, key: string) {
  return (await db.query('SELECT public.propose_bundle($1::date, $2, $3, $4, $5) AS r', [asOf, antecedent, consequent, discountPct, key])).rows[0].r;
}

export async function decideBundle(db: PoolClient, id: string, decision: 'approve' | 'reject' | 'retire', note: string | null) {
  return (await db.query('SELECT public.decide_bundle($1, $2, $3) AS r', [id, decision, note])).rows[0].r;
}
