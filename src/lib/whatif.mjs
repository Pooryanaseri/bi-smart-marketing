// «اگر…» (migration 0150 gives the baseline): what a few changes would add to a month's net profit, each lever with
// its formula and the store's own numbers (GR-09). Plain arithmetic; the assumptions are written next to each result.

/** The levers and their bounds: what the owner may try on the goal page. */
export const WHATIF_LEVERS = {
  price: { label: 'قیمت‌ها', unit: 'درصد گران‌تر', max: 30 },
  newBuyers: { label: 'مشتری تازه', unit: 'نفر بیشتر در ماه', max: 1000 },
  repeat: { label: 'خرید دوباره', unit: 'درصد بیشتر از مشتری‌های قبلی', max: 100 },
  basket: { label: 'سبد خرید', unit: 'درصد بزرگ‌تر (کالای مکمل)', max: 50 },
  discount: { label: 'تخفیف دستی', unit: 'درصد کمتر', max: 100 },
};

const n = (v) => (v == null || v === '' ? null : Number(v));
const clamp = (v, max) => Math.min(Math.max(Number.isFinite(v) ? v : 0, 0), max);

/**
 * base: whatif_baseline (per month). input: { price, newBuyers, repeat, basket, discount } in the units of WHATIF_LEVERS.
 * Returns each lever's monthly net profit added, the total, and the new month against the goal when one is given.
 */
export function whatIf(base, input, goal = null) {
  const rev = n(base.revenue) ?? 0, np = n(base.net_profit) ?? 0, margin = Math.max(n(base.margin) ?? 0, 0);
  const orders = n(base.orders) ?? 0;
  const perOrder = orders > 0 ? np / orders : 0;
  const firstProfit = n(base.first_order_profit) ?? perOrder;
  const v = Object.fromEntries(Object.entries(WHATIF_LEVERS).map(([k, l]) => [k, clamp(Number(input?.[k] ?? 0), l.max)]));
  const out = [];
  if (v.price > 0) {
    const p = v.price / 100;
    // same units at a higher price; how many fewer units would cancel the gain: p / (margin + p)
    out.push({ key: 'price', gain: Math.round(rev * p), assumption: 'همان تعداد فروش با قیمت بالاتر',
      breakEvenDrop: margin + p > 0 ? p / (margin + p) : null,
      terms: [{ label: 'فروش ماهانه', value: Math.round(rev), kind: 'toman' }, { label: 'گران‌تر', value: p, kind: 'pct' }] });
  }
  if (v.newBuyers > 0) {
    out.push({ key: 'newBuyers', gain: Math.round(v.newBuyers * firstProfit), assumption: 'هر مشتری تازه یک خرید، با سود معمول خرید اول',
      terms: [{ label: 'مشتری تازه', value: v.newBuyers, kind: 'count' }, { label: base.first_order_profit == null ? 'سود هر سفارش' : 'سود خرید اول', value: Math.round(firstProfit), kind: 'toman' }] });
  }
  if (v.repeat > 0) {
    out.push({ key: 'repeat', gain: Math.round((n(base.returning_profit) ?? 0) * v.repeat / 100), assumption: 'مشتری‌های قبلی همین‌قدر بیشتر بخرند',
      terms: [{ label: 'سود ماهانه از مشتری‌های قبلی', value: Math.round(n(base.returning_profit) ?? 0), kind: 'toman' }, { label: 'بیشتر', value: v.repeat / 100, kind: 'pct' }] });
  }
  if (v.basket > 0) {
    out.push({ key: 'basket', gain: Math.round(rev * v.basket / 100 * margin), assumption: 'کالای اضافه با حاشیه سود معمول فروشگاه',
      terms: [{ label: 'فروش ماهانه', value: Math.round(rev), kind: 'toman' }, { label: 'بزرگ‌تر', value: v.basket / 100, kind: 'pct' }, { label: 'حاشیه سود', value: margin, kind: 'pct' }] });
  }
  if (v.discount > 0) {
    out.push({ key: 'discount', gain: Math.round((n(base.hand_discount) ?? 0) * v.discount / 100), assumption: 'همان فروش با تخفیف دستی کمتر',
      terms: [{ label: 'تخفیف دستی ماهانه', value: Math.round(n(base.hand_discount) ?? 0), kind: 'toman' }, { label: 'کمتر', value: v.discount / 100, kind: 'pct' }] });
  }
  const added = out.reduce((s, x) => s + x.gain, 0);
  const month = Math.round(np + added);
  const g = n(goal);
  return {
    input: v, levers: out, added, baseline: Math.round(np), month,
    growthPct: np > 0 ? added / np : null,
    goal: g, goalPct: g && g > 0 ? month / g : null, gap: g == null ? null : Math.max(Math.round(g - month), 0),
  };
}
