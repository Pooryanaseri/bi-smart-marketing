import { weeklyScenario, type WeeklyScenario } from './growth-week.ts';
import { plusDays } from './coaching.mjs';
import { weekFlags, type CalendarConfig } from './ml/calendar.mjs';

export type Datum = {
  date: string;
  sales: number;
  profit: number;
  orders: number;
  valid: boolean;
  holiday: boolean;
};
const avg = (v: number[]) => v.reduce((n, x) => n + x, 0) / Math.max(1, v.length);
const q = (v: number[], p: number) =>
  [...v].sort((a, b) => a - b)[Math.min(v.length - 1, Math.floor(v.length * p))] ?? 0;
const names = [
  'میانگین ۷ روز',
  'میانه روزهای هم‌نام',
  'روند تعدیل‌شده',
  'روز مشابه و تقویم',
  'میانه چهار هفته',
  'ترکیب روز مشابه و چهار هفته',
  'میانگین ۸ هفته',
];
export type Estimate = {
  name: string;
  point: number;
  lo: number;
  hi: number;
  wape: number;
  base: number;
  bias: number;
  n: number;
  weak: boolean;
  shift: 'up' | 'down' | null;
  week: number;
};
export type Outlook = {
  coverage?: ReturnType<typeof import('./growth-strategy').capacityReport>['coverage'];
  capacity?: import('./growth-strategy').Capacity;
  weekly?: WeeklyScenario | null;
  sales: Estimate | null;
  profit: Estimate | null;
  holiday: boolean;
  alarm: string;
  days: number;
};
export function outlook(data: Datum[], today: string, config?: CalendarConfig): Outlook {
  const map = new Map(data.map((d) => [d.date, d]));
  // The last 28 complete days are never used to select the method. Each
  // historical prediction uses only observations preceding its own origin.
  const dates = Array.from({ length: 147 }, (_, i) => plusDays(today, i - 140));
  const rows = dates.map((d) => map.get(d));
  const start = rows.findIndex((r, i) => i < 140 && r && r.orders > 0);
  const calendar = dates.map((d, i) =>
    Object.values(weekFlags(plusDays(d, -3), config)).concat(Number(rows[i]?.holiday ?? false)),
  );
  const metric = (key: 'sales' | 'profit'): Estimate | null => {
    if (start < 0 || start > 56) return null;
    const values = rows.map((r, i) =>
      i < 140 && i >= start && r && (key === 'sales' || r.valid) && Number.isFinite(r[key]) ? r[key] : NaN,
    );
    // At each historical origin, compare the last open days to a disjoint
    // same-weekday reference. Never use later readings to locate a break.
    const level = (end: number) => {
      const typical = (day: number) => {
        const refs = Array.from({ length: 7 }, (_, i) => day - 7 * (i + 2))
          .filter((i) => i >= start && !rows[i]?.holiday && Number.isFinite(values[i]))
          .map((i) => values[i]);
        if (refs.length < 5) return null;
        const center = q(refs, 0.5);
        if (
          center <= 0 ||
          q(
            refs.map((v) => Math.abs(v - center)),
            0.5,
          ) >
            0.3 * center
        )
          return null;
        return center;
      };
      const ratios = Array.from({ length: 7 }, (_, i) => end - 1 - i).map((i) => {
        const ref = typical(i);
        return ref && !rows[i]?.holiday && Number.isFinite(values[i]) ? values[i] / ref : NaN;
      });
      for (const shift of ['down', 'up'] as const) {
        const extreme = (x: number) => (shift === 'down' ? x <= 0.6 : x >= 1.5);
        const matches = ratios.filter(extreme);
        if (!ratios.slice(0, 3).every(extreme) && matches.length < 5) continue;
        const scale = q(matches, 0.5);
        return { shift, scale, typical };
      }
      return null;
    };
    // Keep an old level from resurfacing as the reference window moves
    // across a break. Require the change to persist over two full weeks.
    const shifts = Array.from({ length: 141 }, (_, t) => (t < start + 42 ? null : level(t)));
    const fit = (t: number) => {
      const end = Math.min(t, 140),
        past = values.slice(Math.max(start, end - 56), end);
      const valid = past.filter(Number.isFinite);
      if (valid.length < 24 || past.slice(-7).some((x) => !Number.isFinite(x))) return null;
      const prior = valid.slice(-28),
        med = q(prior, 0.5);
      const same = Array.from({ length: 8 }, (_, j) => values[t - 7 * (j + 1)]).filter(Number.isFinite);
      if (same.length < 3) return null;
      const weekday = q(same, 0.5),
        base = avg(valid.slice(-7));
      const trend = q(prior.slice(-7), 0.5) - q(prior.slice(-21, -7), 0.5);
      const low = q(valid, 0.1),
        high = q(valid, 0.9);
      let sum = 0,
        weight = 0;
      for (let i = t - 7; i >= Math.max(start, t - 56); i -= 7) {
        if (!Number.isFinite(values[i])) continue;
        const diff = calendar[t].reduce((n, x, k) => n + Math.abs(x - calendar[i][k]) * (k === 4 ? 4 : 1), 0);
        const w = Math.pow(0.5, (t - i) / 35) / (1 + diff);
        weight += w;
        sum += w * Math.max(low, Math.min(high, values[i]));
      }
      const change = shifts[end];
      const ref = change?.typical(t);
      let adjusted = change && ref && change.scale > 0 && change.scale <= 4 ? ref * change.scale : null;
      let shift = change?.shift ?? null;
      for (let j = end; j >= Math.max(14, end - 35); j--) {
        const signal = shifts[j];
        if (
          !signal ||
          (change && change.shift !== signal.shift) ||
          !shifts.slice(j - 13, j + 1).every((s) => s?.shift === signal.shift)
        )
          continue;
        const matches = [t - 7, t - 14, t - 21]
          .filter((i) => !rows[i]?.holiday && Number.isFinite(values[i]))
          .map((i) => values[i]);
        if (matches.length === 3) {
          adjusted = q(matches, 0.5);
          shift = signal.shift;
        }
        break;
      }
      const candidates = [
        base,
        weekday,
        Math.max(low, Math.min(high, (med + weekday) / 2 + trend / 2)),
        sum / weight,
        med,
        (avg(prior) + weekday) / 2,
        avg(valid),
      ].map((v) => (key === 'sales' ? Math.max(0, v) : v));
      return {
        predictions: adjusted === null ? candidates : candidates.map(() => adjusted),
        base,
        shift,
        adjusted,
      };
    };
    const errors = (from: number) =>
      Array.from({ length: 28 }, (_, i) => i + from).flatMap((t) => {
        const guesses = fit(t),
          actual = values[t];
        return guesses && Number.isFinite(actual)
          ? [
              {
                t,
                actual,
                base: guesses.base - actual,
                shift: guesses.shift,
                err: guesses.predictions.map((g) => g - actual),
              },
            ]
          : [];
      });
    const train = errors(84),
      test = errors(112);
    const denom = avg(test.map((x) => Math.abs(x.actual)));
    const pred = fit(140);
    if (
      train.length < 21 ||
      test.length < 21 ||
      !pred ||
      denom <= 0 ||
      test.filter((x) => x.actual !== 0).length < 8
    )
      return null;
    const loss = (k: number) =>
      avg(train.map((x) => Math.abs(x.err[k]))) + 0.65 * Math.abs(avg(train.map((x) => x.err[k])));
    const selected = names.map((_, i) => i).sort((a, b) => loss(a) - loss(b))[0];
    const err = test.map((x) => x.err[selected]),
      wape = avg(err.map(Math.abs)) / denom,
      base = avg(test.map((x) => Math.abs(x.base))) / denom;
    const bias = avg(err) / denom;
    // A long good history cannot authorize spending after a sudden change.
    const recent = test.filter((x) => x.t >= 133);
    const amount = avg(recent.map((x) => Math.abs(x.actual)));
    const unverifiedShift =
      !!pred.shift &&
      (pred.adjusted === null ||
        recent.length !== 7 ||
        recent.some((x) => x.shift !== pred.shift) ||
        !amount ||
        avg(recent.map((x) => Math.abs(x.err[selected]))) > 0.6 * amount ||
        Math.abs(avg(recent.map((x) => x.err[selected]))) > 0.25 * amount);
    const weak = unverifiedShift || wape > 0.6 || Math.abs(bias) > 0.25 || wape > base + 0.05;
    const point = Math.round(pred.predictions[selected]);
    const radius = Math.ceil(q(err.map(Math.abs), 0.8));
    const week = Array.from({ length: 7 }, (_, i) =>
      rows[140 + i]?.holiday ? 0 : Math.round(fit(140 + i)?.predictions[selected] ?? point),
    ).reduce((a, b) => a + b, 0);
    return {
      name: pred.adjusted !== null ? 'روز مشابه با تعدیل تغییر اخیر' : names[selected],
      shift: pred.shift,
      point,
      lo: key === 'sales' ? Math.max(0, point - radius) : point - radius,
      hi: point + radius,
      wape,
      base,
      bias,
      n: test.length,
      weak,
      week,
    };
  };
  // Robust same-weekday deviation, with a practical floor when MAD is zero.
  const last = rows[139],
    ref = Array.from({ length: 12 }, (_, i) => rows[132 - i * 7])
      .filter((r): r is Datum => !!r && !r.holiday && !!last && r.date >= (rows[start]?.date ?? today))
      .map((r) => r.sales);
  const center = q(ref, 0.5),
    mad = q(
      ref.map((v) => Math.abs(v - center)),
      0.5,
    );
  const alarm =
    last &&
    !last.holiday &&
    ref.length >= 8 &&
    center > 0 &&
    Math.abs(last.sales - center) > Math.max(center * 0.3, 3 * 1.4826 * mad)
      ? (last.sales < center ? 'افت' : 'رشد') +
        ' غیرعادی فروش دیروز نسبت به روزهای هم‌نام. ثبت صندوق، مناسبت و فاکتور بزرگ را جدا بررسی کن.'
      : '';
  const weekly = weeklyScenario(rows, start),
    sales = metric('sales'),
    profit = metric('profit');
  if (weekly?.interruption || weekly?.collapse) {
    if (sales) sales.weak = true;
    if (profit) profit.weak = true;
  }
  return {
    weekly,
    sales,
    profit,
    holiday: !!rows[140]?.holiday,
    alarm: weekly?.interruption
      ? 'توقف غیرعادی فروش در روزهای معمول فروش. ثبت صندوق، تعطیلی و موجودی را بررسی کن. تا بازگشت فروش، برآورد هفتگی متوقف است.'
      : weekly?.collapse
        ? 'افت شدید فروش نسبت به روزهای باز هم‌نام. تا بررسی صندوق، تعطیلی و موجودی پیشنهاد اجرایی متوقف است.'
        : alarm,
    days: start < 0 ? 0 : 140 - start,
  };
}
