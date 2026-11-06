import type { PoolClient } from 'pg';

/** Model registry and predictions (migrations 0032-0033, PDF §21). Training runs in jobs; this module only reads. */
export type ModelKey = 'churn_logreg' | 'next_purchase_30d' | 'clv_180d';
export const MODEL_KEYS: ModelKey[] = ['churn_logreg', 'next_purchase_30d', 'clv_180d'];
export const MODEL_FA: Record<ModelKey, { title: string; target: string; rule: string; kind: 'logistic' | 'linear_log' }> = {
  churn_logreg: { title: 'رفتن مشتری ۹۰ روزه', target: 'نبود خرید معتبر تکمیل‌شده در ۹۰ روز پس از روز برش', rule: 'قاعده تازگی، دفعات و مبلغ خرید: clip(روز از آخرین خرید ÷ (k × فاصله خرید) − ۱، ۰، ۱)', kind: 'logistic' },
  next_purchase_30d: { title: 'خرید در ۳۰ روز آینده', target: 'دست‌کم یک خرید معتبر تکمیل‌شده در ۳۰ روز پس از روز برش', rule: 'min(۱، ۳۰ ÷ فاصله خرید)؛ همان احتمال خرید ارگانیک دروازه‌های کمپین', kind: 'logistic' },
  clv_180d: { title: 'ارزش ۱۸۰ روزه مشتری', target: 'جمع سود خالص (پس از تخفیف و اعتبار خرید) خریدهای معتبر تکمیل‌شده در ۱۸۰ روز پس از روز برش', rule: 'AOV × ۱۸۰ ÷ فاصله خرید × حاشیه (ارزش مشتری از روی قاعده در ۱۸۰ روز)', kind: 'linear_log' },
};

export interface Contribution { feature: string; contribution: number; direction: string }
export interface Prediction {
  model_key: ModelKey; as_of: string; probability: number | null; predicted_value: number | null; source: 'model' | 'rule_fallback';
  model_version: string; horizon_days: number;
  explanation: { top_contributions?: Contribution[]; validation_auc?: number; validation?: Record<string, number>; reason?: string; rule?: string };
}
/** 0032 named it raises_churn / lowers_churn; 0033 raises / lowers (in the model's own target). */
export const raises = (c: Contribution) => c.direction.startsWith('raises');

export interface Metric { n: number; positives?: number; auc?: number; brier?: number; log_loss?: number;
  mae?: number; rmse?: number; spearman?: number | null; top_decile_capture?: number | null; mean_predicted?: number; mean_actual?: number }
export interface ModelRow {
  id: string; model_key: ModelKey; version: string; status: string; algorithm: string; target_definition: string;
  horizon_days: number; features: { names: string[] }; coefficients: { intercept: number; weights: Record<string, number>; smearing?: number } | null;
  training: Record<string, unknown>; metrics: {
    validation?: { model: Metric; rule_baseline: Metric; previous_champion: Metric | null };
    calibration?: { from: number; to: number; n: number; predicted: number; observed: number }[];
  };
  decision_reason: string; trained_at: string; promoted_at: string | null; retired_at: string | null;
}
export interface ModelRun { model_key: ModelKey; run_type: string; as_of: string; duration_ms: number | null; rows: number; psi: number | null; drift_flag: boolean; detail: Record<string, unknown>; created_at: string }

export const FEATURE_FA: Record<string, string> = {
  log_recency: 'روز از آخرین خرید', log_orders: 'تعداد کل سفارش‌ها', log_frequency: 'تعداد خرید در بازه', log_monetary: 'مبلغ خرید در بازه',
  log_aov: 'میانگین ارزش سفارش', single_purchase: 'فقط یک خرید', recency_over_ipi: 'غیبت نسبت به فاصله معمول خرید',
  return_rate: 'نرخ مرجوعی', discount_ratio: 'سهم خرید تخفیف‌دار', log_net_profit: 'سود خالص بازه', avg_margin: 'حاشیه سود',
};
export const MODEL_STATUS_FA: Record<string, string> = { champion: 'قهرمان (فعال)', candidate: 'چالشگر', rejected: 'ردشده', retired: 'بازنشسته' };

const PRED_COLS = `model_key, as_of::text, probability::float8 AS probability, predicted_value::float8 AS predicted_value, source, model_version, horizon_days, explanation`;

/** The latest stored prediction of each model for one customer (RLS: the caller's seller only). */
export async function getPredictions(db: PoolClient, customerId: string): Promise<Partial<Record<ModelKey, Prediction>>> {
  const { rows } = await db.query(
    `SELECT DISTINCT ON (model_key) ${PRED_COLS} FROM public.ml_predictions WHERE customer_id = $1 ORDER BY model_key, as_of DESC`, [customerId]);
  return Object.fromEntries(rows.map((r: Prediction) => [r.model_key, r]));
}

export async function getChurnPrediction(db: PoolClient, customerId: string): Promise<Prediction | null> {
  return (await getPredictions(db, customerId)).churn_logreg ?? null;
}

export async function listModels(db: PoolClient, limit = 30): Promise<ModelRow[]> {
  return (await db.query(
    `SELECT id, model_key, version, status, algorithm, target_definition, horizon_days, features, coefficients, training, metrics,
            decision_reason, trained_at, promoted_at, retired_at
       FROM public.ml_models ORDER BY model_key, (status = 'champion') DESC, trained_at DESC LIMIT $1`, [limit])).rows;
}

export async function listRuns(db: PoolClient, limit = 30): Promise<ModelRun[]> {
  return (await db.query(
    `SELECT model_key, run_type, as_of::text, duration_ms, rows, psi::float8 AS psi, drift_flag, detail, created_at
       FROM public.ml_runs ORDER BY created_at DESC LIMIT $1`, [limit])).rows;
}

/** Customers ranked by one model's stored prediction on its latest scored day, with the explanation. */
export async function listPredictions(db: PoolClient, key: ModelKey, { limit = 50, offset = 0, min = 0 } = {}) {
  return (await db.query(
    `SELECT p.customer_id, c.code, p.as_of::text, p.probability::float8 AS probability, p.predicted_value::float8 AS predicted_value,
            p.source, p.model_version, p.explanation
       FROM public.ml_predictions p JOIN public.customers c ON c.seller_id = p.seller_id AND c.id = p.customer_id
      WHERE p.model_key = $4 AND coalesce(p.probability, p.predicted_value) >= $3
        AND p.as_of = (SELECT max(as_of) FROM public.ml_predictions WHERE model_key = $4)
      ORDER BY coalesce(p.probability, p.predicted_value) DESC, c.code LIMIT $1 OFFSET $2`, [limit, offset, min, key])).rows;
}

export const listChurnPredictions = (db: PoolClient, o: { limit?: number; offset?: number; minProbability?: number } = {}) =>
  listPredictions(db, 'churn_logreg', { limit: o.limit, offset: o.offset, min: o.minProbability ?? 0 });

/** Persian wording of a registry decision, from the stored numbers (the English decision_reason stays the audit source). */
export function decisionFa(m: ModelRow): string {
  const v = m.metrics.validation;
  const t = m.training as { train_rows?: number; train_positives?: number; validation_rows?: number };
  const n = (x: number | null | undefined) => (x == null ? '—' : x.toLocaleString('fa-IR', { maximumFractionDigits: 4 }));
  if (!v) return `داده کافی نیست: ${n(t.train_rows ?? 0)} ردیف آموزش (${n(t.train_positives ?? 0)} نمونه مثبت) و ${n(t.validation_rows ?? 0)} ردیف اعتبارسنجی؛ قاعده می‌ماند.`;
  const logistic = MODEL_FA[m.model_key]?.kind !== 'linear_log';
  const score = (x: Metric) => (logistic ? `AUC ${n(x.auc)}، Brier ${n(x.brier)}` : `خطای مطلق ${n(x.mae)} تومان، Spearman ${n(x.spearman)}، سهم دهک برتر ${n(x.top_decile_capture)}`);
  const base = `این مدل: ${score(v.model)} · قاعده: ${score(v.rule_baseline)}${v.previous_champion ? ` · قهرمان قبلی: ${score(v.previous_champion)}` : ''}`;
  if (m.status === 'champion' || m.status === 'retired') return `ارتقا یافت؛ ${base}.`;
  return `چالشگر ماند (در همه معیارها به اندازه لازم بهتر از قاعده یا قهرمان نبود)؛ ${base}.`;
}

/** Uplift model (migration 0045): latest registry entry, the champion if any, and the stored scores. */
export interface UpliftModelState {
  latest: { version: string; status: string; decision_reason: string; trained_at: string; metrics: Record<string, unknown>; training: Record<string, unknown> } | null;
  champion: { version: string; promoted_at: string | null } | null;
  scores: { customers: number; as_of: string | null; positive: number; negative: number };
}

export async function getUpliftModel(db: PoolClient): Promise<UpliftModelState> {
  const latest = (await db.query(`SELECT version, status, decision_reason, (trained_at AT TIME ZONE 'Asia/Tehran')::date::text AS trained_at, metrics, training FROM public.ml_models
    WHERE model_key = 'uplift_tlearner' ORDER BY ml_models.trained_at DESC LIMIT 1`)).rows[0] ?? null;
  const champion = (await db.query(`SELECT version, promoted_at FROM public.ml_models WHERE model_key = 'uplift_tlearner' AND status = 'champion' LIMIT 1`)).rows[0] ?? null;
  const sc = (await db.query(`SELECT count(*)::int AS customers, max(as_of)::text AS as_of, count(*) FILTER (WHERE uplift_pp > 0)::int AS positive,
    count(*) FILTER (WHERE uplift_pp < 0)::int AS negative FROM public.uplift_scores`)).rows[0];
  return { latest, champion, scores: sc };
}
