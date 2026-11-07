import type { PoolClient } from 'pg';

/** Advanced market basket and bundles (migration 0035, PDF §7). Statistics and the GR-06 / GR-07 gates live in SQL. */
export const BUNDLE_STATUS_FA: Record<string, string> = { proposed: 'در انتظار تأیید مالک', approved: 'فعال', rejected: 'ردشده', retired: 'پایان‌یافته' };

export const getSignificantRules = async (db: PoolClient, asOf: string) =>
  (await db.query('SELECT * FROM public.basket_rule_significance($1::date)', [asOf])).rows;
/**
 * What /basket shows of the significance table, worked out where the rows are (110k on a large store) instead of
 * sending them all: the 15 strongest unordered pairs with 2+ co-purchases (the first direction in the function's own
 * order, then q ascending, lift descending, that order breaking ties), the significant pairs, and the first row's
 * evidence (window, number of pairs tested). The same as filtering getSignificantRules in the page.
 */
export async function getBasketPairs(db: PoolClient, asOf: string) {
  const { rows } = await db.query(`
    WITH r AS MATERIALIZED (SELECT * FROM public.basket_rule_significance($1::date) WITH ORDINALITY),
    one AS (SELECT DISTINCT ON (least(r.antecedent_product_id, r.consequent_product_id), greatest(r.antecedent_product_id, r.consequent_product_id)) r.*
              FROM r WHERE r.pair_count >= 2
             ORDER BY least(r.antecedent_product_id, r.consequent_product_id), greatest(r.antecedent_product_id, r.consequent_product_id), r.ordinality),
    top AS (SELECT * FROM one ORDER BY coalesce(one.q_value, 0), coalesce(one.lift, 0) DESC, one.ordinality LIMIT 15),
    summary AS (SELECT count(*) FILTER (WHERE r.significant) AS significant_rows, (SELECT r1.evidence FROM r r1 WHERE r1.ordinality = 1) AS first_evidence FROM r)
    SELECT s.significant_rows, s.first_evidence, t.*
      FROM summary s LEFT JOIN top t ON true
     ORDER BY coalesce(t.q_value, 0), coalesce(t.lift, 0) DESC, t.ordinality`, [asOf]);
  const head = rows[0];
  return {
    pairs: rows.filter((r) => r.ordinality != null).map(({ significant_rows: _s, first_evidence: _e, ordinality: _o, ...rule }) => rule),
    significant: Number(head?.significant_rows ?? 0) / 2,
    evidence: head?.first_evidence ?? null,
  };
}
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
