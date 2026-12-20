import type { Journal, Past } from '../modules/coaching';
import { plusDays } from './coaching.mjs';
import { reviewAdvice } from './growth-review.ts';
import { work, type Work } from './growth-target.ts';

type Round = { date: string; attempts: number; wins: number; net: number; late: boolean };
type RecordOfWork = {
  rounds: Round[];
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
    if (r.decision === 'stop') m.pause = 'مدیر این کار را متوقف کرده است.';
    else if (r.impact?.status === 'loss') m.pause = 'مقایسه دوره‌ای به زیان این روش بود.';
    else if (advice.caution || advice.conflict) m.pause = 'تغییر سود یا اختلاف شواهد نیاز به بررسی دارد.';
    else if (r.decision === 'adapt' && (line || item.tactic === work[key].tactic))
      m.pause = 'مدیر خواسته روش اجرا تغییر کند.';
    const link = r.linked?.find((v) => v.key === key);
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
export function interpret(memory: StoreMemory, date: string) {
  const blocked: Work[] = [],
    preferred: Work[] = [],
    caps: Partial<Record<Work, number>> = {};
  const rows: { key: Work; message: string; lesson: string; last: string }[] = [];
  const recent = (d: string) => d <= date && d >= plusDays(date, -89);
  for (const key of keys) {
    const m = memory[key];
    if (!m || m.last > date) continue;
    const rounds = m.rounds.filter((t) => recent(t.date));
    const last = rounds.slice(0, 2);
    const paired = m.comparison && recent(m.comparison.date) ? m.comparison : undefined;
    let advice = 'برای تغییر برنامه شواهد کافی نداریم.';
    if (m.pause) {
      blocked.push(key);
      advice = m.pause + ' تا بازبینی، پیشنهاد خودکار متوقف است.';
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
        (paired ? (paired.gain ? 'مقایسه دوره‌ای مثبت بود. ' : 'مقایسه دوره‌ای منفی بود. ') : '') +
        advice,
    });
  }
  return { blocked, caps, preferred, rows };
}
