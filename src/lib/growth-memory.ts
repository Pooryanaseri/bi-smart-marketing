import type { Journal, Past } from '../modules/coaching';
import { plusDays } from './coaching.mjs';
import { reviewAdvice } from './growth-review.ts';
import { work, type Work } from './growth-target.ts';

type Round = { date: string; attempts: number; wins: number; net: number; minutes?: number; late: boolean };
type RecordOfWork = {
  rounds: Round[];
  pilots?: { date: string; attempts: number; wins: number }[];
  pause?: string;
  last: string;
  lesson: string;
  comparison?: { date: string; gain: boolean; protocol?: 2 };
};
export type StoreMemory = Partial<Record<Work, RecordOfWork>>;
const keys = Object.keys(work) as Work[];
const fa = (n: number) => n.toLocaleString('fa-IR');

// Derived only from the owner's closed journal. No customer data or free-form
// classifier. A combined assignment yields two independent execution counts.
export function remember(memory: StoreMemory, item: Past): StoreMemory {
  const next = { ...memory },
    r = item.review;
  for (const key of keys) {
    const line = (item.bundle ?? (item.assignment ? [item.assignment] : [])).find((l) => l.key === key);
    if (!line && item.counter !== key) continue;
    const prev = memory[key];
    const m: RecordOfWork = {
      ...prev,
      rounds: prev?.rounds ?? [],
      last: item.closed,
      lesson: r.lesson.slice(0, 200),
    };
    const advice = reviewAdvice(item, r);
    if (r.impact?.kind === 'paired' && ['gain', 'loss'].includes(r.impact.status) && !r.disrupted)
      m.comparison = { date: item.closed, protocol: r.impact.protocol, gain: r.impact.status === 'gain' };
    const decision = r.decisions?.[key] ?? r.decision;
    const component = r.components?.find((c) => c.key === key);
    if (component?.net != null && component.net <= 0)
      m.pause = 'برآورد گروه مقایسه پس از هزینه و زمان مثبت نبود.';
    else if (decision === 'stop') m.pause = 'مدیر این کار را متوقف کرده است.';
    else if (r.impact?.status === 'loss') m.pause = 'مقایسه دوره‌ای به زیان این روش بود.';
    else if (
      (!item.bundle && advice.caution) ||
      advice.conflict ||
      (item.bundle && advice.change != null && advice.change < 0 && !component?.net)
    )
      m.pause = 'تغییر سود یا اختلاف شواهد نیاز به بررسی دارد.';
    else if (decision === 'adapt' && (line || item.tactic === work[key].tactic))
      m.pause = 'مدیر خواسته روش اجرا تغییر کند.';
    const link = r.linked?.find((v) => v.key === key);
    if (
      line?.trial &&
      r.finalDay &&
      item.due < item.closed &&
      !r.disrupted &&
      !r.campaign &&
      link &&
      link.n > 0 &&
      link.wins <= link.n &&
      !m.pilots?.some((t) => t.date === item.due)
    ) {
      m.pilots = [{ date: item.due, attempts: link.n, wins: link.wins }, ...(m.pilots ?? [])].slice(0, 12);
    }
    // Count only mature, completed calendar days. Never turn a missed store
    // quota into evidence against an individual contact or add-on.
    if (
      line &&
      !line.trial &&
      r.finalDay &&
      r.finalDay.costsKnown === true &&
      item.due < item.closed &&
      !r.disrupted &&
      !r.campaign &&
      (!item.forecastRecord ||
        (r.extraCost != null &&
          r.actualMinutes != null &&
          r.finalDay.recorded &&
          r.actualMinutes <= item.forecastRecord.minutes)) &&
      !r.extraCost &&
      !r.impact?.cost &&
      link &&
      link.n >= 0 &&
      link.wins >= 0 &&
      link.wins <= link.n &&
      line.count > 0 &&
      !m.rounds.some((t) => t.date === item.due)
    ) {
      const late = link.n < line.count && item.checks.some((c) => c.barrier === 'time');
      if (link.n >= line.count || late)
        m.rounds = [
          {
            date: item.due,
            attempts: link.n,
            wins: link.wins,
            minutes: line.minutes != null ? Math.ceil((line.minutes * link.n) / line.count) : 0,
            net: Math.floor(link.profit - (line.cost * link.n) / line.count),
            late,
          },
          ...m.rounds,
        ].slice(0, 12);
    }
    next[key] = m;
  }
  return next;
}
export function memoryOf(j: Pick<Journal, 'profile' | 'history'>) {
  return (
    j.profile.memory ??
    j.history
      .slice()
      .reverse()
      .reduce(remember, {} as StoreMemory)
  );
}
// Beta(1,1) updating with discounted evidence. This estimates observed
// conversion, not uplift. A weighted sample shrinks as observations age.
// Regularized incomplete beta for fractional, recency-weighted counts.
// Continued fraction on the smaller tail, with log-space normalization.
function logGamma(x: number) {
  const c = [
    676.5203681218851, -1259.1392167224028, 771.3234287776531, -176.6150291621406, 12.507343278686905,
    -0.13857109526572012, 9.984369578019572e-6, 1.5056327351493116e-7,
  ];
  const z = x - 1,
    t = z + 7.5;
  return (
    0.5 * Math.log(2 * Math.PI) +
    (z + 0.5) * Math.log(t) -
    t +
    Math.log(c.reduce((s, n, i) => s + n / (z + i + 1), 0.9999999999998099))
  );
}
export function belowRate(x: number, a: number, b: number): number {
  if (x <= 0) return 0;
  if (x >= 1) return 1;
  const swap = x > (a + 1) / (a + b + 2);
  if (swap) {
    x = 1 - x;
    [a, b] = [b, a];
  }

  const front =
    Math.exp(logGamma(a + b) - logGamma(a) - logGamma(b) + a * Math.log(x) + b * Math.log1p(-x)) / a;
  if (!front) return swap ? 1 : 0;
  const stable = (v: number) => (Math.abs(v) < 1e-280 ? 1e-280 : v);
  let c = 1,
    d = 1 / stable(1 - ((a + b) * x) / (a + 1)),
    f = d;
  for (let m = 1; m <= 500; m++) {
    const k = a + 2 * m;
    let factor = 1;
    for (const v of [(m * (b - m) * x) / ((k - 1) * k), (-(a + m) * (a + b + m) * x) / (k * (k + 1))]) {
      d = 1 / stable(1 + v * d);
      c = stable(1 + v / c);
      factor = d * c;
      f *= factor;
    }
    if (Math.abs(factor - 1) < 1e-12) return Math.min(1, Math.max(0, swap ? 1 - front * f : front * f));
  }
  return 0.5; // No decisive signal on numerical non-convergence.
}
export function posterior(rounds: Round[], date: string, floor = 0.05) {
  let alpha = 1,
    beta = 1;
  for (const r of rounds) {
    const age = (Date.parse(date) - Date.parse(r.date)) / 86400000;
    if (!Number.isFinite(age) || age < 0 || age >= 90 || r.late || r.attempts < r.wins || r.wins < 0)
      continue;
    const weight = 2 ** (-age / 30);
    alpha += r.wins * weight;
    beta += (r.attempts - r.wins) * weight;
  }
  const n = alpha + beta,
    mean = alpha / n;
  return {
    effective: n - 2,
    mean,
    sd: Math.sqrt((alpha * beta) / (n * n * (n + 1))),
    belowFive: belowRate(0.05, alpha, beta),
    below: belowRate(floor, alpha, beta),
  };
}
export function interpret(
  memory: StoreMemory,
  date: string,
  policy: { contactFloor?: number; addonFloor?: number; minuteValue?: number } = {},
) {
  const blocked: Work[] = [],
    preferred: Work[] = [],
    caps: Partial<Record<Work, number>> = {};
  const caution: Partial<Record<Work, number>> = {};
  const rows: { key: Work; message: string; lesson: string; last: string }[] = [];
  const recent = (d: string) => d <= date && d >= plusDays(date, -89);
  for (const key of keys) {
    const m = memory[key];
    if (!m || m.last > date) continue;
    const floor = Math.min(
      100,
      Math.max(0, (key === 'contacts' ? policy.contactFloor : policy.addonFloor) ?? 5),
    );
    const rounds = m.rounds
      .filter((t) => recent(t.date))
      .map((t) => ({ ...t, net: t.net - (t.minutes ?? 0) * (policy.minuteValue ?? 0) }));
    const last = rounds.slice(0, 2);
    const pilots = m.pilots?.filter((r) => recent(r.date)) ?? [];
    const paired = m.comparison?.protocol === 2 && recent(m.comparison.date) ? m.comparison : undefined;
    const stats = posterior(rounds, date, floor / 100),
      fresh = posterior(rounds.slice(0, 2), date),
      older = posterior(rounds.slice(2), date);
    const drift =
      fresh.effective >= 8 &&
      older.effective >= 8 &&
      older.mean - fresh.mean > 2 * Math.sqrt(fresh.sd ** 2 + older.sd ** 2);
    if (stats.effective >= 5) caution[key] = Math.max(0.15, 1 - stats.sd / stats.mean);
    let advice = 'برای تغییر برنامه شواهد کافی نداریم.';
    if (m.pause) {
      blocked.push(key);
      advice = m.pause + ' تا بازبینی، پیشنهاد خودکار متوقف است.';
    } else if (
      stats.below >= 0.95 &&
      stats.effective >= 5 &&
      rounds.filter((t) => !t.late && t.attempts > 0).length >= 2
    ) {
      blocked.push(key);
      advice =
        'احتمال نرخ خرید زیر کف ' +
        fa(floor) +
        '٪ حدود ' +
        fa(Math.round(stats.below * 1000) / 10) +
        '٪ است. تا بازبینی، روش متوقف است.';
    } else if (stats.effective >= 5 && stats.below >= 0.8) {
      caps[key] = 1;
      advice = 'نرخ خرید احتمالاً زیر کف فروشگاه است. فقط یک آزمون محدود انجام بده.';
    } else if (drift) {
      caps[key] = 1;
      advice = 'افت نرخ خرید نسبت به دوره‌های قبل دیده شد. علت را با یک آزمون کوچک بررسی کن.';
    } else if (
      last.length === 2 &&
      (last.every((t) => t.late) || last.every((t) => !t.late && (!t.wins || t.net <= 0)))
    ) {
      caps[key] = 1;
      advice =
        (last[0].late
          ? 'دو بار کمبود وقت مانع اجرا شد.'
          : 'در دو اجرای کامل اخیر خرید مرتبط سودآور ثبت نشد.') + ' فعلاً حداکثر یک مورد اضافه را امتحان کن.';
    } else if (
      paired?.gain ||
      (stats.effective >= 3 &&
        stats.below < 0.2 &&
        last.length === 2 &&
        last.every((t) => !t.late && t.wins > 0 && t.net > 0))
    ) {
      preferred.push(key);
      advice = 'در تساوی فروش، سود، زمان و هزینه، این اقدام اولویت دارد.';
    }
    const complete = rounds.filter((t) => !t.late);
    const total = (field: 'attempts' | 'wins') => complete.reduce((n, t) => n + t[field], 0);
    rows.push({
      key,
      lesson: m.lesson,
      last: m.last,
      message:
        work[key].title +
        ' · ' +
        fa(complete.length) +
        ' روز اجرای کامل، ' +
        fa(total('wins')) +
        ' خرید مرتبط از ' +
        fa(total('attempts')) +
        ' اقدام. ' +
        (pilots.length
          ? 'آزمون جداگانه بدون برآورد مالی · ' +
            fa(pilots.reduce((n, r) => n + r.wins, 0)) +
            ' خرید مرتبط از ' +
            fa(pilots.reduce((n, r) => n + r.attempts, 0)) +
            ' تلاش. '
          : '') +
        (stats.effective >= 5
          ? 'نرخ خرید تعدیل‌شده ' + fa(Math.round(100 * stats.mean)) + '٪ با وزن بیشتر برای روزهای تازه. '
          : 'نمونه مؤثر برای اعلام نرخ کم است. ') +
        (paired ? (paired.gain ? 'مقایسه دوره‌ای مثبت بود. ' : 'مقایسه دوره‌ای منفی بود. ') : '') +
        advice,
    });
  }
  return { blocked, caps, preferred, rows, caution };
}
