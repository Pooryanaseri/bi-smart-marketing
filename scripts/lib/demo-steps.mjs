// The sample stores and their nightly analyses, as `npm run demo:setup` runs them (shared with
// scripts/build-supabase-demo.mjs, which records the same steps as one SQL file). The sample history ends on
// `anchor`: today on the business calendar (Asia/Tehran) unless --anchor=YYYY-MM-DD, so the demo's dates are
// current and the app needs no ANALYTICS_AS_OF. The same rows (fixed keys) move to the new dates on a re-run.

/** today on the business calendar, or --anchor=YYYY-MM-DD */
export function demoAnchor(argv = process.argv, now = new Date()) {
  const a = argv.find((x) => x.startsWith('--anchor='))?.split('=')[1];
  if (a && !/^\d{4}-\d{2}-\d{2}$/.test(a)) throw new Error(`invalid --anchor: ${a}`);
  return a || new Intl.DateTimeFormat('en-CA', { timeZone: 'Asia/Tehran' }).format(now);
}

/** [name, node args] per step; run each with SEED_ANCHOR=anchor in the environment */
export const demoSteps = (anchor) => [
  ['فروشگاه نمونه', ['scripts/seed.mjs', '--allow-nonlocal']],
  ['تحلیل مشتری‌ها', ['scripts/jobs/refresh-analytics.mjs', `--as-of=${anchor}`]],
  ['سبد خرید', ['scripts/jobs/refresh-affinity.mjs', `--as-of=${anchor}`]],
  ['پیشنهادها', ['scripts/jobs/generate-suggestions.mjs', `--as-of=${anchor}`]],
  ['از داده تا ارزش', ['scripts/jobs/refresh-insights.mjs', `--as-of=${anchor}`]],
  ['مدل‌ها', ['scripts/jobs/train-models.mjs', `--as-of=${anchor}`]],
  ['امتیاز مدل‌ها', ['scripts/jobs/score-models.mjs', `--as-of=${anchor}`]],
  ['پیش‌بینی فروش', ['scripts/jobs/forecast-sales.mjs', `--as-of=${anchor}`]],
  ['گزارش‌ها', ['scripts/jobs/refresh-reports.mjs', `--as-of=${anchor}`]],
];
