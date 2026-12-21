import type { Datum } from './growth-forecast';
const sum = (values: number[]) => values.reduce((n, x) => n + x, 0);
const avg = (values: number[]) => sum(values) / Math.max(1, values.length);
const median = (values: number[]) => {
  const s = values.slice().sort((x, y) => x - y);
  return ((s[Math.floor(s.length / 2)] ?? 0) + (s[Math.ceil(s.length / 2) - 1] ?? 0)) / 2;
};
export type WeeklyScenario = {
  n: number;
  observed: number;
  sold: number;
  probability: number;
  size: number;
  sales: number;
  profit?: number;
  weak: boolean;
  irregular: boolean;
  interruption: boolean;
  collapse: boolean;
  wape?: number;
  base?: number;
  low: number;
  high: number;
  open: number;
  bias?: number;
  method: string;
};
const methods = ['احتمال فروش و مبلغ روز فروش', 'هموارسازی تقاضای پراکنده', 'میانه هفته‌های اخیر'];
// All parameters and the weekly forecast use only observations before the
// origin. Future rows contribute only the known holiday flag.
function predict(history: Datum[], open: number) {
  const recent = history.slice(-56).filter((d) => !d.holiday || d.orders > 0);
  const positive = recent.filter((d) => d.orders > 0 && d.sales > 0);
  if (!positive.length || recent.length < 14) return null;
  const probability = positive.length / recent.length;
  const size = avg(positive.map((d) => d.sales));
  let p = 0,
    volume = 0;
  for (const d of history.filter((x) => !x.holiday || x.orders > 0)) {
    const hit = d.orders > 0 && d.sales > 0;
    p += 0.1 * (Number(hit) - p);
    if (hit) volume = volume === 0 ? d.sales : volume + 0.2 * (d.sales - volume);
  }
  const rates: number[] = [];
  for (let end = history.length; end >= 7 && rates.length < 8; end -= 7) {
    const week = history.slice(end - 7, end).filter((d) => !d.holiday || d.orders > 0);
    if (week.length) rates.push(avg(week.map((d) => d.sales)));
  }
  return {
    probability,
    size,
    observed: recent.length,
    sold: positive.length,
    amounts: [probability * size, p * volume, median(rates)].map((v) => Math.max(0, Math.round(v * open))),
    margin: recent.every((d) => d.valid && Number.isFinite(d.profit))
      ? sum(recent.map((d) => d.profit)) / sum(recent.map((d) => d.sales))
      : undefined,
  };
}
export function weeklyScenario(rows: (Datum | undefined)[], start: number): WeeklyScenario | null {
  if (
    start < 0 ||
    start > 112 ||
    rows.slice(start, 140).some((d) => !d || !Number.isFinite(d.sales) || d.sales < 0)
  )
    return null;
  const history = rows.slice(start, 140) as Datum[];
  const open = 7 - rows.slice(140, 147).filter((d) => d?.holiday).length;
  const now = predict(history, open);
  if (!now || now.sold < 2 || !open) return null;
  const trials = [];
  for (let t = history.length - 84; t < history.length; t += 7) {
    if (t < 28) continue;
    const week = history.slice(t, t + 7);
    const model = predict(history.slice(0, t), week.filter((d) => !d.holiday).length);
    if (!model) continue;
    trials.push({
      actual: sum(week.map((d) => d.sales)),
      est: model.amounts,
      base: sum(history.slice(t - 7, t).map((d) => d.sales)),
    });
  }
  const test = trials.slice(-6),
    train = trials.slice(0, -6);
  const errors = methods.map((_, k) => sum(train.map((t) => Math.abs(t.actual - t.est[k]))));
  const k = train.length >= 3 ? errors.indexOf(Math.min(...errors)) : 0;
  const actual = sum(test.map((t) => t.actual));
  const differences = test.map((t) => t.est[k] - t.actual);
  const wape = actual ? sum(differences.map(Math.abs)) / actual : undefined;
  const bias = actual ? sum(differences) / actual : undefined;
  const base = actual ? sum(test.map((t) => Math.abs(t.base - t.actual))) / actual : undefined;
  // With fewer than two sale-days per week, a few lucky validation weeks
  // are not enough. Require repeat demand and an undominated receipt stream.
  const soldDays = history.filter((d) => d.sales > 0).map((d) => d.sales);
  const recentWeeks = Array.from({ length: 8 }, (_, i) =>
    history.slice(history.length - 56 + i * 7, history.length - 49 + i * 7),
  );
  const irregular =
    now.probability < 2 / 7 &&
    (history.length < 56 ||
      recentWeeks.filter((w) => w.some((d) => d.sales > 0)).length < 7 ||
      Math.max(...soldDays) > 4 * median(soldDays));
  // Compare only like open weekdays. A regular weekly seller is not a
  // daily seller with six missed days. Ignore known closures.
  const openDays = history.map((d, i) => ({ d, i })).filter(({ d }) => !d.holiday);
  const missed = openDays.slice(-7).filter(({ d, i }) => {
    if (d.sales > 0) return false;
    const refs = Array.from({ length: 6 }, (_, k) => history[i - (k + 1) * 7]).filter((v) => v && !v.holiday);
    return refs.length >= 4 && refs.filter((v) => v.sales > 0).length >= refs.length * 0.8;
  });
  const interruption =
    (missed.length >= 3 && openDays.slice(-3).every(({ d }) => d.sales === 0)) ||
    (missed.length > 0 && history.slice(-7).every((d) => d.sales === 0));
  const comparable = openDays
    .filter(({ i }) => i >= history.length - 7)
    .flatMap(({ d, i }) => {
      const refs = Array.from({ length: 6 }, (_, k) => history[i - (k + 1) * 7]).filter(
        (v) => v && !v.holiday,
      );
      const usual = median(refs.map((v) => v.sales));
      return usual > 0 && refs.length >= 4 && refs.filter((v) => v.sales > 0).length >= refs.length * 0.8
        ? [{ usual, value: d.sales }]
        : [];
    });
  const collapse =
    comparable.length >= 3 &&
    comparable.filter((v) => v.value <= v.usual * 0.25).length >= Math.ceil(comparable.length * 0.7) &&
    sum(comparable.map((v) => v.value)) <= 0.25 * sum(comparable.map((v) => v.usual));
  const weak =
    collapse ||
    interruption ||
    irregular ||
    test.length < 6 ||
    test.filter((t) => t.actual > 0).length < 4 ||
    now.sold < 5 ||
    wape == null ||
    base == null ||
    bias == null ||
    wape > 0.5 ||
    Math.abs(bias) > 0.25 ||
    wape > base + 0.05 ||
    !history.slice(-14).some((d) => d.orders > 0);
  const sales = now.amounts[k],
    radius = Math.max(0, ...differences.map(Math.abs));
  return {
    n: test.length,
    observed: now.observed,
    sold: now.sold,
    probability: now.probability,
    size: Math.round(now.size),
    open,
    method: methods[k],
    sales,
    profit: !weak && now.margin != null ? Math.round(sales * now.margin) : undefined,
    weak,
    irregular,
    interruption,
    collapse,
    wape,
    base,
    bias,
    low: Math.max(0, sales - radius),
    high: sales + radius,
  };
}
