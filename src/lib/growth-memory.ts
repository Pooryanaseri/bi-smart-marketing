import type { Journal, Past } from '../modules/coaching';
import { plusDays } from './coaching.mjs';
import { reviewAdvice } from './growth-review.ts';
import { work, type Work } from './growth-target.ts';

type Round = { date: string; attempts: number; wins: number; net: number; late: boolean };
type RecordOfWork = {
  rounds: Round[];
  pilots?: { date: string; attempts: number; wins: number }[];
  pause?: string;
  last: string;
  lesson: string;
  comparison?: { date: string; gain: boolean };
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
      m.comparison = { date: item.closed, gain: r.impact.status === 'gain' };
    const decision = r.decisions?.[key] ?? r.decision;
    if (decision === 'stop') m.pause = 'مدیر این کار را متوقف کرده است.';
    else if (r.impact?.status === 'loss') m.pause = 'مقایسه دوره‌ای به زیان این روش بود.';
    else if (advice.caution || advice.conflict) m.pause = 'تغییر سود یا اختلاف شواهد نیاز به بررسی دارد.';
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
export function posterior(rounds: Round[], date: string) {
  let alpha = 1,
    beta = 1;
  for (const r of rounds) {
    const age = (Date.parse(date) - Date.parse(r.date)) / 86400000;
    if (!Number.isFinite(age) || age < 0 || age >= 90 || r.late || r.attempts < r.wins || r.wins < 0) continue;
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
    belowFive: alpha === 1 ? 1 - 0.95 ** beta : 0,
  };
}
export function interpret(memory: StoreMemory, date: string) {
  const blocked: Work[] = [],
    preferred: Work[] = [],
    caps: Partial<Record<Work, number>> = {};
  const caution: Partial<Record<Work, number>> = {};
  const rows: { key: Work; message: string; lesson: string; last: string }[] = [];
  const recent = (d: string) => d <= date && d >= plusDays(date, -89);
  for (const key of keys) {
    const m = memory[key];
    if (!m || m.last > date) continue;
    const rounds = m.rounds.filter((t) => recent(t.date));
    const last = rounds.slice(0, 2);
    const pilots = m.pilots?.filter((r) => recent(r.date)) ?? [];
    const paired = m.comparison && recent(m.comparison.date) ? m.comparison : undefined;
    const stats = posterior(rounds, date),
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
    } else if (stats.belowFive >= 0.95 && last.length === 2) {
      blocked.push(key);
      advice = 'با این حجم اجرا و نبود خرید، احتمال نرخ خرید زیر پنج درصد بالاست. روش را بازبینی کن.';
    } else if (drift) {
      caps[key] = 1;
      advice = 'افت نرخ خرید نسبت به دوره‌های قبل دیده شد. علت را با یک آزمون کوچک بررسی کن.';
    } else if (
      last.length === 2 &&
      (last.every((t) => t.late) || last.every((t) => !t.late && (!t.wins || t.net <= 0)))
    ) {
      caps[key] = 1;
      advice =
        (last[0].late ? 'دو بار کمبود وقت مانع اجرا شد.' : 'در دو اجرای کامل اخیر خرید مرتبط سودآور ثبت نشد.') +
        ' فعلاً حداکثر یک مورد اضافه را امتحان کن.';
    } else if (paired?.gain || (last.length === 2 && last.every((t) => !t.late && t.wins > 0 && t.net > 0))) {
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
