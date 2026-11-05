// The sample stores and their nightly analyses, as `npm run demo:setup` runs them (shared with
// scripts/build-supabase-demo.mjs, which records the same steps as one SQL file).
import { SEED_ANCHOR } from '../seed.mjs';

export const DEMO_STEPS = [
  ['فروشگاه نمونه', ['scripts/seed.mjs', '--allow-nonlocal']],
  ['تحلیل مشتری‌ها', ['scripts/jobs/refresh-analytics.mjs', `--as-of=${SEED_ANCHOR}`]],
  ['سبد خرید', ['scripts/jobs/refresh-affinity.mjs', `--as-of=${SEED_ANCHOR}`]],
  ['پیشنهادها', ['scripts/jobs/generate-suggestions.mjs', `--as-of=${SEED_ANCHOR}`]],
  ['از داده تا ارزش', ['scripts/jobs/refresh-insights.mjs', `--as-of=${SEED_ANCHOR}`]],
  ['مدل‌ها', ['scripts/jobs/train-models.mjs', `--as-of=${SEED_ANCHOR}`]],
  ['امتیاز مدل‌ها', ['scripts/jobs/score-models.mjs', `--as-of=${SEED_ANCHOR}`]],
  ['پیش‌بینی فروش', ['scripts/jobs/forecast-sales.mjs', `--as-of=${SEED_ANCHOR}`]],
  ['گزارش‌ها', ['scripts/jobs/refresh-reports.mjs', `--as-of=${SEED_ANCHOR}`]],
];
