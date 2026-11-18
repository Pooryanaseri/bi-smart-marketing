// Recommender / Market Basket — public contract of the module (GR-02).
// Rule metrics and activation live in SQL (public.market_basket_rules).
import type { PoolClient } from 'pg';

export interface BasketRule {
  antecedentId: string;
  antecedentSku: string;
  antecedentName: string;
  consequentId: string;
  consequentSku: string;
  consequentName: string;
  transactions: number;
  antecedentCount: number;
  consequentCount: number;
  pairCount: number;
  support: number;
  confidence: number;
  lift: number;
  consequentUnitProfit: number;
  consequentInStock: boolean;
  isActive: boolean;
  score: number;
  evidence: {
    window_days: number;
    formulas: { support: string; confidence: string; lift: string };
    activation: { min_pair_count: number; pair_count_ok: boolean; lift_above_1: boolean };
    score_weights: { profit: number; confidence: number; in_stock: number };
  };
}

/**
 * REST compatibility adapter: retain the live SQL function, requested as_of date,
 * active filter and score ordering used by the existing endpoint. Do not substitute
 * market_basket_active_rules here: its nightly snapshot has different freshness semantics.
 */
export async function getMarketBasketApiRows(db: PoolClient, asOf: string, activeOnly = true) {
  const { rows } = await db.query(
    'SELECT * FROM public.market_basket_rules($1::date) WHERE NOT $2 OR is_active ORDER BY score DESC NULLS LAST',
    [asOf, activeOnly]
  );
  return rows;
}

export async function getBasketRules(db: PoolClient, asOf: string, { activeOnly = true } = {}): Promise<BasketRule[]> {
  // active rules: the nightly stored copy while current (migration 0077), same rows as the live WHERE is_active
  const { rows } = await db.query(
    activeOnly ? 'SELECT * FROM public.market_basket_active_rules($1::date)' : 'SELECT * FROM public.market_basket_rules($1::date)',
    [asOf]
  );
  return rows.map((r) => ({
    antecedentId: r.antecedent_product_id,
    antecedentSku: r.antecedent_sku,
    antecedentName: r.antecedent_name,
    consequentId: r.consequent_product_id,
    consequentSku: r.consequent_sku,
    consequentName: r.consequent_name,
    transactions: r.transactions,
    antecedentCount: r.antecedent_count,
    consequentCount: r.consequent_count,
    pairCount: r.pair_count,
    support: Number(r.support),
    confidence: Number(r.confidence),
    lift: Number(r.lift),
    consequentUnitProfit: Number(r.consequent_unit_profit),
    consequentInStock: r.consequent_in_stock,
    isActive: r.is_active,
    score: Number(r.score),
    evidence: r.evidence,
  }));
}

/** Plain-Persian evidence for one rule (GR-09). */
export function explainRule(r: BasketRule, fmtInt: (n: number) => string, fmtDec: (n: number) => string): string[] {
  return [
    `از ${fmtInt(r.transactions)} فاکتور معتبر در ${fmtInt(r.evidence.window_days)} روز اخیر، ${fmtInt(r.antecedentCount)} فاکتور «${r.antecedentName}» داشتند و ${fmtInt(r.pairCount)} فاکتور هر دو کالا را.`,
    `اطمینان = ${fmtInt(r.pairCount)} ÷ ${fmtInt(r.antecedentCount)} = ${fmtDec(r.confidence * 100)}٪ · پشتیبانی = ${fmtDec(r.support * 100)}٪.`,
    `«${r.consequentName}» به‌طور عادی در ${fmtDec((r.consequentCount / r.transactions) * 100)}٪ فاکتورها هست؛ بالابری ${fmtDec(r.lift)} برابر.`,
    `فعال است چون ${fmtInt(r.pairCount)} ≥ حداقل نمونه ${fmtInt(r.evidence.activation.min_pair_count)} و بالابری > ۱.`,
  ];
}
