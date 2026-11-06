// Is a prediction model in use, and if not, how far is it from enough data? (pure; unit-tested)
// The training jobs already refuse to train below these minimums (train-models.mjs, train-uplift.mjs); this only
// reads what they recorded so the page can say «غیرفعال تا داده کافی» with the numbers behind it.

/**
 * @param {{ status: string, version: string, training: Record<string, any>, metrics: Record<string, any> }[]} rows newest first, one model
 * @param {'logistic' | 'linear_log' | 'uplift'} kind
 * @returns {{ state: 'active' | 'waiting_data' | 'rules_better' | 'not_trained', progress: { label: string, have: number, need: number }[] }}
 */
export function modelReadiness(rows, kind) {
  if (rows.some((r) => r.status === 'champion')) return { state: 'active', progress: [] };
  const latest = rows[0];
  if (!latest) return { state: 'not_trained', progress: [] };
  const t = latest.training ?? {};
  if (String(latest.version).endsWith('.insufficient')) {
    if (kind === 'uplift') {
      const m = t.minimums ?? {};
      return { state: 'waiting_data', progress: [
        { label: 'مشتری در گروه آزمون (آموزش)', have: t.train_treated ?? 0, need: m.treated ?? 200 },
        { label: 'مشتری در گروه مقایسه (آموزش)', have: t.train_control ?? 0, need: m.control ?? 100 },
      ] };
    }
    const rows_ = t.train_rows ?? 0, pos = t.train_positives ?? 0, need = t.min_train_rows ?? 200, cls = t.min_class ?? 20;
    const progress = [{ label: 'نمونه آموزش', have: rows_, need }, { label: kind === 'logistic' ? 'نمونه مثبت' : 'نمونه با سود', have: pos, need: cls }];
    if (kind === 'logistic') progress.push({ label: 'نمونه منفی', have: Math.max(0, rows_ - pos), need: cls });
    progress.push({ label: 'نمونه اعتبارسنجی', have: t.validation_rows ?? 0, need: 30 });
    return { state: 'waiting_data', progress };
  }
  return { state: 'rules_better', progress: [] };
}

export const READINESS_FA = {
  active: 'فعال',
  waiting_data: 'غیرفعال تا داده کافی',
  rules_better: 'غیرفعال: هنوز بهتر از قاعده ساده نیست',
  not_trained: 'غیرفعال: هنوز آموزش ندیده',
};
