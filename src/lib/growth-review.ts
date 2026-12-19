import { plusDays, barriers } from './coaching.mjs';
import type { CampaignSignal } from '../modules/coaching/events';
import type { Plan, Past } from '../modules/coaching';

const fa = (n: number) => n.toLocaleString('fa-IR', { maximumFractionDigits: 1 });
export function campaignResult(e: CampaignSignal) {
  const unknown = (reason: string) => ({ valid: false, reason, positive: false });
  if (!e.status || e.status === 'pending') return unknown('زمان سنجش کامل نشده یا گزارش آماده نیست.');
  if (
    e.status === 'insufficient_sample' ||
    !e.minimum ||
    !e.treated ||
    !e.control ||
    Math.min(e.treated, e.control) < Math.max(2, e.minimum)
  )
    return unknown('تعداد افراد دو گروه برای نتیجه‌گیری کافی نیست.');
  if (
    !e.complete ||
    !['positive', 'not_positive'].includes(e.status) ||
    e.low == null ||
    e.high == null ||
    e.profit == null ||
    e.low > e.high ||
    ![e.low, e.high, e.profit].every(Number.isFinite)
  )
    return unknown('گزارش مقایسه کامل نیست.');
  const positive = e.status === 'positive' && e.low > 0 && e.profit > 0;
  return {
    valid: true,
    positive,
    reason: positive
      ? 'گزارش گروه مقایسه از سود بیشتر این کمپین پشتیبانی می‌کند.'
      : e.high < 0
        ? 'بازه برآورد سود این کمپین زیر صفر است. پیش از تکرار، هزینه و مخاطب را بازبینی کن.'
        : 'شواهد کافی برای سود بیشتر این کمپین نداریم.',
  };
}

export type PathGoal = {
  id: string;
  title: string;
  metric: string;
  threshold: number;
  start: string;
  due: string;
  initial: number | null;
};
export type ReflectionLog = {
  obstacle: string;
  exception: string;
  next: string;
  confidence: number;
  date: string;
};
export type Observation = {
  asOf: string;
  amount: number | null;
  profit: number | null;
  reliable: boolean;
  reason: string;
};
export function assess(a: Plan, end: Observation | undefined) {
  const start = a.initial;
  const base = { eligible: false, met: false, improved: false, profitDown: false, delta: null as number | null };
  if (!start || !end || !a.metric || a.threshold == null || start.amount == null || end.amount == null)
    return { ...base, reason: 'برای مقایسه دو هفته کامل، عدد شروع یا پایان در دسترس نیست.' };
  if (!start.reliable || !end.reliable || start.profit == null || end.profit == null)
    return { ...base, reason: start.reason || end.reason || 'کیفیت داده کافی نیست.' };
  if (start.asOf !== plusDays(a.started, -1) || end.asOf > a.due || end.asOf < plusDays(start.asOf, 7))
    return { ...base, reason: 'هنوز دو هفته مستقل و هم‌تراز در بازه برنامه نداریم.' };
  const delta = end.amount - start.amount;
  const improved = delta > 0,
    met = end.amount >= a.threshold;
  const profitDown = end.profit != null && start.profit != null && end.profit < start.profit;
  const reason =
    (met ? 'عدد مطلوب حاصل شد. ' : improved ? 'بهتر شد، ولی هنوز به عدد مطلوب نرسید. ' : 'عدد مطلوب حاصل نشد. ') +
    (profitDown ? 'هم‌زمان سود هفته افت کرد. هزینه و تخفیف را بررسی کن. ' : '') +
    (a.done >= a.target && !met
      ? 'کار کامل است. فرض پشت اقدام را بازبینی کن.'
      : a.done < a.target
        ? 'اجرا ناقص است. پیش از قضاوت درباره روش، مانع اجرا را پیدا کن.'
        : '');
  return { eligible: true, met, improved, delta, profitDown, reason };
}

export function learn(history: Past[], focus: string, metric: string) {
  const rows = history.filter((a) => a.focus === focus && a.metric === metric).slice(0, 12);
  const groups = new Map<
    string,
    {
      action: string;
      unit: string;
      counter?: string;
      wins: number;
      trials: number;
      risks: number;
      blocked: boolean;
    }
  >();
  let excluded = 0;
  for (const a of rows) {
    const key = a.counter ? 'event:' + a.counter : 'manual:' + a.action.trim().replace(/\s+/g, ' ') + ':' + a.unit;
    const g = groups.get(key) ?? {
      action: a.action,
      unit: a.unit,
      counter: a.counter,
      wins: 0,
      trials: 0,
      risks: 0,
      blocked: a.review.decision !== 'repeat',
    };
    groups.set(key, g);
    const study = assess(a, a.review.observation);
    if (!study.eligible || a.done < a.target || a.review.disrupted || a.review.observation?.asOf !== a.due) {
      excluded++;
      continue;
    }
    g.trials++;
    if (study.profitDown || (a.review.campaign && !campaignResult(a.review.campaign).positive)) g.risks++;
    else if (study.met && study.improved) g.wins++;
  }
  const methods = [...groups.values()]
    .filter((g) => g.trials > 0)
    .sort((a, b) => b.wins - a.wins || a.risks - b.risks);
  const preferred = methods.find((g) => !g.blocked && g.trials >= 2 && g.risks === 0 && g.wins > g.trials / 2);
  const avoid = methods.filter((g) => g.risks > 0 || (g.trials >= 2 && g.wins === 0));
  return {
    methods,
    preferred,
    avoid,
    excluded,
    summary: preferred
      ? 'در ' +
        fa(preferred.wins) +
        ' دوره از ' +
        fa(preferred.trials) +
        ' اجرای قابل مقایسه، عدد بهتر شد و به حد مطلوب رسید. تکرار محدود را بررسی کن.'
      : avoid.length
        ? 'افت سود، ابهام در نتیجه کمپین یا نرسیدن مکرر به هدف دیده شده است. این بار یک جزء را تغییر بده.'
        : 'هنوز تجربه تکرارشده کافی برای ترجیح یک روش نداریم.',
  };
}

export function schedule(a: Plan, today: string) {
  if (today >= a.due) return { kind: 'final', date: a.due, label: 'مرور نهایی و تصمیم درباره ادامه' };
  const elapsed = Math.floor((Date.parse(today) - Date.parse(a.started)) / 86400000);
  const last = a.checks.find((c) => c.session && !c.automatic);
  const monthly = elapsed >= 30 ? plusDays(a.started, Math.floor(elapsed / 30) * 30) : null;
  if (monthly && (!last || last.day < monthly))
    return { kind: 'monthly', date: monthly, label: 'مرور ماهانه · کدام فرض را تغییر می‌دهی؟' };
  const weekly = elapsed >= 7 ? plusDays(a.started, Math.floor(elapsed / 7) * 7) : null;
  if (weekly && (!last || last.day < weekly))
    return { kind: 'weekly', date: weekly, label: 'مرور هفتگی · چه چیزی بهتر از انتظار پیش رفت؟' };
  const next = Math.min(7 - (elapsed % 7), 30 - (elapsed % 30));
  const date = plusDays(today, next);
  return { kind: 'next', date: date < a.due ? date : a.due, label: 'مرور بعدی' };
}

export function habitEvidence(history: Past[]) {
  const entries = history.slice(0, 12);
  const dimensions = [
    ['هدف‌گذاری عددی', (a: Past) => !!a.metric && !!a.threshold],
    ['ثبت فرض و شاهد رد آن', (a: Past) => !!a.hypothesis && !!a.disproof],
    ['پیگیری حین اجرا', (a: Past) => a.checks.some((c) => !c.automatic)],
    ['مقایسه دو هفته مستقل', (a: Past) => assess(a, a.review.observation).eligible],
    ['بازنگری روش', (a: Past) => !!a.review.reflection],
  ] as const;
  return dimensions.map(([name, fn]) => {
    const recent = entries.slice(0, 6),
      prior = entries.slice(6);
    const hits = recent.filter(fn).length;
    return { name, hits, total: recent.length, previous: prior.filter(fn).length, prior: prior.length };
  });
}

export function sessionPrompt(seen: string[], obstacle: string, confidence: number) {
  if (confidence < 7) return 'چه تغییری اقدام را کوچک‌تر می‌کند تا اطمینانت یک پله بیشتر شود؟';
  if (obstacle !== 'none' && seen.includes(obstacle))
    return 'این مانع تکرار شده. کدام قاعده کاری را می‌توانی عوض کنی؟';
  if (obstacle !== 'none') return barriers[obstacle][1] + ' از این پیشنهاد چه بخشی را انتخاب می‌کنی؟';
  return 'چه چیزی کمک کرد و کدام بخش را در نوبت بعد تکرار می‌کنی؟';
}
