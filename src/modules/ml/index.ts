import type { PoolClient } from 'pg';

/** Model registry and churn predictions (migration 0032, PDF §21). Training runs in jobs; this module only reads. */
export interface ChurnPrediction {
  as_of: string; probability: number; source: 'model' | 'rule_fallback'; model_version: string; horizon_days: number;
  explanation: {
    top_contributions?: { feature: string; contribution: number; direction: 'raises_churn' | 'lowers_churn' }[];
    validation_auc?: number; reason?: string; rule?: string;
  };
}

export interface ModelRow {
  id: string; model_key: string; version: string; status: string; algorithm: string; target_definition: string;
  horizon_days: number; features: { names: string[] }; coefficients: { intercept: number; weights: Record<string, number> } | null;
  training: Record<string, unknown>; metrics: {
    validation?: { model: Metric; rule_baseline: Metric; previous_champion: Metric | null };
    calibration?: { from: number; to: number; n: number; predicted: number; observed: number }[];
  };
  decision_reason: string; trained_at: string; promoted_at: string | null; retired_at: string | null;
}
export interface Metric { n: number; positives: number; auc: number; brier: number; log_loss: number }
export interface ModelRun { run_type: string; as_of: string; duration_ms: number | null; rows: number; psi: number | null; drift_flag: boolean; detail: Record<string, unknown>; created_at: string }

export const FEATURE_FA: Record<string, string> = {
  log_recency: 'روز از آخرین خرید', log_orders: 'تعداد کل سفارش‌ها', log_frequency: 'تعداد خرید در بازه', log_monetary: 'مبلغ خرید در بازه',
  log_aov: 'میانگین ارزش سفارش', single_purchase: 'فقط یک خرید', recency_over_ipi: 'غیبت نسبت به فاصله معمول خرید',
  return_rate: 'نرخ مرجوعی', discount_ratio: 'سهم خرید تخفیف‌دار',
};
export const MODEL_STATUS_FA: Record<string, string> = { champion: 'قهرمان (فعال)', candidate: 'چالشگر', rejected: 'ردشده', retired: 'بازنشسته' };

/** The latest stored churn prediction of one customer (RLS: the caller's seller only). */
export async function getChurnPrediction(db: PoolClient, customerId: string): Promise<ChurnPrediction | null> {
  const r = (await db.query(
    `SELECT as_of::text, probability::float8 AS probability, source, model_version, horizon_days, explanation
       FROM public.ml_predictions WHERE model_key = 'churn_logreg' AND customer_id = $1 ORDER BY as_of DESC LIMIT 1`, [customerId])).rows[0];
  return r ?? null;
}

export async function listModels(db: PoolClient, limit = 20): Promise<ModelRow[]> {
  return (await db.query(
    `SELECT id, model_key, version, status, algorithm, target_definition, horizon_days, features, coefficients, training, metrics,
            decision_reason, trained_at, promoted_at, retired_at
       FROM public.ml_models ORDER BY (status = 'champion') DESC, trained_at DESC LIMIT $1`, [limit])).rows;
}

export async function listRuns(db: PoolClient, limit = 20): Promise<ModelRun[]> {
  return (await db.query(
    `SELECT run_type, as_of::text, duration_ms, rows, psi::float8 AS psi, drift_flag, detail, created_at
       FROM public.ml_runs ORDER BY created_at DESC LIMIT $1`, [limit])).rows;
}

/** Customers ranked by stored churn probability on the latest scored day, with the explanation. */
export async function listChurnPredictions(db: PoolClient, { limit = 50, offset = 0, minProbability = 0 } = {}) {
  return (await db.query(
    `SELECT p.customer_id, c.code, p.as_of::text, p.probability::float8 AS probability, p.source, p.model_version, p.explanation
       FROM public.ml_predictions p JOIN public.customers c ON c.seller_id = p.seller_id AND c.id = p.customer_id
      WHERE p.model_key = 'churn_logreg' AND p.probability >= $3
        AND p.as_of = (SELECT max(as_of) FROM public.ml_predictions WHERE model_key = 'churn_logreg')
      ORDER BY p.probability DESC, c.code LIMIT $1 OFFSET $2`, [limit, offset, minProbability])).rows;
}

/** Persian wording of a registry decision, from the stored numbers (the English decision_reason stays the audit source). */
export function decisionFa(m: ModelRow): string {
  const v = m.metrics.validation;
  const t = m.training as { train_rows?: number; train_positives?: number; validation_rows?: number };
  const n = (x: number) => x.toLocaleString('fa-IR', { maximumFractionDigits: 4 });
  if (!v) return `داده کافی نیست: ${n(t.train_rows ?? 0)} ردیف آموزش (${n(t.train_positives ?? 0)} ریزش‌کرده) و ${n(t.validation_rows ?? 0)} ردیف اعتبارسنجی؛ قاعده RFM می‌ماند.`;
  const base = `AUC این مدل ${n(v.model.auc)} در برابر قاعده ${n(v.rule_baseline.auc)}${v.previous_champion ? ` و قهرمان قبلی ${n(v.previous_champion.auc)}` : ''}؛ Brier ${n(v.model.brier)} در برابر قاعده ${n(v.rule_baseline.brier)}`;
  if (m.status === 'champion' || m.status === 'retired') return `ارتقا یافت: ${base}.`;
  return `چالشگر ماند (نه بهتر از قاعده یا قهرمان به اندازه لازم): ${base}.`;
}
