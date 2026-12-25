import { costConflict, outcome } from './growth-outcome.ts';
import { plusDays, barriers } from './coaching.mjs';
import type { CampaignSignal } from '../modules/coaching/events';
import type { Plan, Past } from '../modules/coaching';

const fa = (n: number) => n.toLocaleString('fa-IR', { maximumFractionDigits: 1 });
export function campaignResult(e: CampaignSignal) {
  const unknown = (reason: string) => ({ valid: false, reason, positive: false });
  if (![e.treated, e.control, e.minimum].every((n) => n == null || (Number.isSafeInteger(n) && n >= 0)))
    return unknown('تعداد افراد گزارش معتبر نیست.');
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
    e.profit < e.low ||
    e.profit > e.high ||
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
  strategy?: string;
  previous?: string;
  due?: string;
  obstacle: string;
  exception: string;
  next: string;
  confidence: number;
  date: string;
};
export type Observation = {
  sales?: number;
  asOf: string;
  amount: number | null;
  profit: number | null;
  reliable: boolean;
  reason: string;
  revisedStart?: { amount: number | null; profit: number | null };
};
export function assess(
  a: Pick<Plan, 'started' | 'due' | 'initial' | 'metric' | 'threshold' | 'done' | 'target'>,
  end: Observation | undefined,
) {
  const start = a.initial;
  const base = {
    eligible: false,
    met: false,
    improved: false,
    profitDown: false,
    delta: null as number | null,
  };
  if (!start || !end || !a.metric || a.threshold == null || start.amount == null || end.amount == null)
    return { ...base, reason: 'برای مقایسه دو هفته کامل، عدد شروع یا پایان در دسترس نیست.' };
  if (end.revisedStart)
    return {
      ...base,
      reason:
        'ارقام هفته شروع بعداً تغییر کرده‌اند. ثبت دیرهنگام یا برگشت فاکتور را بررسی کن. این دوره مبنای پیشنهاد تکرار قرار نمی‌گیرد.',
    };
  if (!start.reliable || !end.reliable || start.profit == null || end.profit == null)
    return { ...base, reason: start.reason || end.reason || 'کیفیت داده کافی نیست.' };
  if (
    ![start.amount, end.amount, a.threshold, start.profit, end.profit, a.target, a.done].every(
      Number.isFinite,
    ) ||
    a.threshold <= 0 ||
    a.target <= 0 ||
    a.done < 0 ||
    a.done > a.target
  )
    return { ...base, reason: 'عدد معتبر برای مقایسه نداریم.' };
  if (
    [a.started, a.due, start.asOf, end.asOf].some(
      (d) => !/^\d{4}-\d{2}-\d{2}$/.test(d) || !Number.isFinite(Date.parse(d)) || plusDays(d, 0) !== d,
    )
  )
    return { ...base, reason: 'تاریخ برنامه معتبر نیست.' };
  if (start.asOf !== plusDays(a.started, -1))
    return { ...base, reason: 'داده شروع با روز پیش از برنامه هم‌تراز نیست.' };
  if (a.due < plusDays(a.started, 6))
    return { ...base, reason: 'برنامه کوتاه‌تر از هفت روز است. فقط اجرای تعهد را بررسی کن.' };
  if (end.asOf > a.due || end.asOf < plusDays(start.asOf, 7))
    return { ...base, reason: 'هنوز دو هفته مستقل و هم‌تراز در بازه برنامه نداریم.' };
  const delta = end.amount - start.amount;
  const improved = delta > 0,
    met = end.amount >= a.threshold;
  const profitDown = end.profit != null && start.profit != null && end.profit < start.profit;
  const reason =
    (end.asOf < a.due ? 'نمای میانی تا آخرین روز کامل. ' : '') +
    (met
      ? 'عدد مطلوب حاصل شد. '
      : improved
        ? 'بهتر شد، ولی هنوز به عدد مطلوب نرسید. '
        : 'عدد مطلوب حاصل نشد. ') +
    (profitDown ? 'هم‌زمان سود هفته افت کرد. هزینه و تخفیف را بررسی کن. ' : '') +
    (a.done >= a.target && !met
      ? 'کار کامل است. فرض پشت اقدام را بازبینی کن.'
      : a.done < a.target
        ? 'اجرا ناقص است. پیش از قضاوت درباره روش، مانع اجرا را پیدا کن.'
        : '');
  return { eligible: true, met, improved, delta, profitDown, reason };
}

export type ReviewFacts = {
  result?: Past['review']['result'];
  impact?: import('./growth-impact').Impact;
  observation?: Observation;
  campaign?: CampaignSignal;
  disrupted?: string;
  outcome: string;
  components?: import('./growth-components').Component[];
  actualMinutes?: number;
  extraCost?: number;
};

export function assessmentBasis(
  a: Plan,
): Pick<
  Plan,
  | 'started'
  | 'due'
  | 'metric'
  | 'threshold'
  | 'initial'
  | 'done'
  | 'target'
  | 'counter'
  | 'tactic'
  | 'minuteValue'
  | 'portfolio'
  | 'forecastRecord'
> {
  const {
    started,
    due,
    metric,
    threshold,
    initial,
    done,
    target,
    counter,
    tactic,
    minuteValue,
    portfolio,
    forecastRecord,
  } = a;
  return {
    started,
    due,
    metric,
    threshold,
    initial,
    done,
    target,
    counter,
    tactic,
    minuteValue,
    portfolio,
    forecastRecord,
  };
}
export function reviewAdvice(a: ReturnType<typeof assessmentBasis>, review: ReviewFacts) {
  const r = assess(a, review.observation);
  const rate = a.minuteValue ?? 0;
  const time =
    rate === 0
      ? 0
      : review.actualMinutes != null &&
          Number.isSafeInteger(review.actualMinutes) &&
          review.actualMinutes >= 0
        ? review.actualMinutes * rate
        : null;
  const cost =
    review.extraCost != null && review.extraCost >= 0 && time != null ? review.extraCost + time : null;
  const final = r.eligible && review.observation?.asOf === a.due;
  const invalid = costConflict(review);
  const score = a.forecastRecord ? outcome(a, review) : undefined;
  const change =
    final && !invalid && cost != null && Number.isSafeInteger(cost) && cost >= 0
      ? review.observation!.profit! - (a.forecastRecord?.baseProfit ?? a.initial!.profit!) - cost
      : null;
  const economicTarget = a.metric === 'weeklyProfit' && a.minuteValue != null;
  const saleDelta =
    (review.observation?.sales ?? (a.metric === 'goods' ? review.observation?.amount : null) ?? NaN) -
    (a.initial?.sales ?? (a.metric === 'goods' ? a.initial?.amount : null) ?? NaN);
  const dual = score
    ? score.win
    : !!a.portfolio &&
      change != null &&
      change >= a.portfolio.net &&
      (!a.portfolio.sales || saleDelta >= a.portfolio.sales);
  const achieved = a.portfolio
    ? dual
    : economicTarget
      ? change != null && change >= a.threshold! - a.initial!.amount!
      : r.met;
  const conflict =
    final &&
    (!economicTarget || change != null) &&
    ((achieved && ['miss', 'partial'].includes(review.outcome)) || (!achieved && review.outcome === 'met'));
  const signal = review.campaign && campaignResult(review.campaign);
  const adverse = review.components?.some((c) => c.net != null && c.net <= 0);
  const caution =
    invalid ||
    !!adverse ||
    review.impact?.status === 'loss' ||
    r.profitDown ||
    (change != null && change < 0) ||
    !!(signal && !signal.positive);
  const feedback = (kind: string, question: string) => ({
    kind,
    question,
    conflict,
    change,
    caution,
    final,
    study:
      a.portfolio && final
        ? {
            ...r,
            met: achieved,
            improved: achieved,
            reason: achieved ? 'برآورد درآمد و سود تأمین شد.' : 'تحقق هم‌زمان درآمد و سود تأیید نشد.',
          }
        : economicTarget && final
          ? {
              ...r,
              met: achieved,
              improved: change != null && change > 0,
              delta: change,
              reason:
                change == null
                  ? 'اطلاعات هزینه و زمان ناقص است.'
                  : achieved
                    ? 'هدف سود اقتصادی محقق شد.'
                    : 'هدف سود اقتصادی محقق نشد.',
            }
          : r,
  });
  if (invalid)
    return feedback(
      'cost',
      'مجموع هزینه یا زمان اقدام‌ها بیشتر از کل گزارش است. پیش از تصمیم، ارقام را تطبیق بده.',
    );
  if (review.impact?.kind === 'paired') return feedback('paired', review.impact.message);
  if (a.forecastRecord && !a.portfolio && score)
    return feedback(
      'daily',
      score.reason ||
        (score.win
          ? 'درآمد و سود اقتصادی به برآورد رسیدند. چه عامل دیگری ممکن است اثر گذاشته باشد؟'
          : 'به برآورد هم‌زمان درآمد، سود یا منابع نرسیدی. کدام فرض را بازبینی می‌کنی؟'),
    );
  if (!a.metric)
    return feedback('manual', 'چه نشانه‌ای از تغییر دیدی؟ برای آزمون بعدی کدام عدد را ثبت می‌کنی؟');
  if (!r.eligible) return feedback('unavailable', r.reason + ' چه مدرکی برای قضاوت کم است؟');
  if (!final) return feedback('pending', 'این مقایسه موقت است. تا پایان موعد چه چیزی را زیر نظر می‌گیری؟');
  if ((change != null && change < 0) || r.profitDown)
    return feedback(
      'loss',
      'سود هفته پس از در نظر گرفتن هزینه‌های مشخص‌شده کمتر است. کدام هزینه یا تخفیف را پیش از تکرار بازبینی می‌کنی؟',
    );
  if (adverse)
    return feedback('component', 'دست‌کم یک اقدام پس از مقایسه سود مثبت نداشت. آن را جداگانه مرور کن.');
  if (signal && !signal.positive)
    return feedback('campaign', signal.reason + ' برای سنجش بهتر چه چیزی را تغییر می‌دهی؟');
  if (review.disrupted?.trim())
    return feedback(
      'disrupted',
      'چه سهمی از تغییر ممکن است به اتفاق هم‌زمان مربوط باشد؟ در نوبت بعد چگونه آن را جدا می‌کنی؟',
    );
  if (a.done < a.target)
    return feedback(
      'partial',
      'بخشی از کار انجام نشده است. چه مانعی را می‌توانی با یک تغییر کوچک برطرف کنی؟',
    );
  if (a.portfolio && !achieved)
    return feedback(
      'miss',
      score?.reason ||
        (score && 'over' in score && score.over
          ? 'هزینه یا زمان از برنامه فراتر رفت. سقف اجرا را بازبینی کن.'
          : 'درآمد و سود اقتصادی با هم به برآورد نرسیدند یا شواهد کامل نیست. پیش از تکرار، اختلاف هر دو را بررسی کن.'),
    );
  if (conflict)
    return feedback(
      'conflict',
      'برداشت تو و عدد ثبت‌شده متفاوت‌اند. کدام بخش نتیجه در این عدد دیده نمی‌شود؟',
    );
  if (time === null)
    return feedback('time', 'زمان واقعی اجرای کار را ثبت کن. بدون آن سود اقتصادی قابل ارزیابی نیست.');
  if (change === null)
    return feedback(
      'cost',
      'چه هزینه‌ای بیرون از فاکتورها داشتی؟ تا روشن شدن هزینه، درباره تکرار روش پیشنهاد نمی‌دهم.',
    );
  if (economicTarget && !achieved)
    return feedback('miss', 'سود پس از کسر هزینه و ارزش زمان به هدف نرسید. چه تغییری لازم است؟');
  if (!a.portfolio && !r.met)
    return feedback(
      'miss',
      'تعهد انجام شده ولی عدد به هدف نرسیده است. اگر تنها یک چیز را عوض کنی، چه چیزی را می‌آزمایی؟',
    );
  if (!a.portfolio && !r.improved)
    return feedback('flat', 'حد مطلوب از ابتدا برقرار بود. قصدت حفظ وضعیت بود یا رشد؟');
  if (change === 0)
    return feedback(
      'unchanged',
      'سود پس از هزینه تغییری نکرده است. این کار با وقتی که گذاشتی چه ارزشی داشت؟',
    );
  if (a.counter && !a.tactic?.trim())
    return feedback(
      'unspecified',
      'چه روشی را به کار بردی؟ تعداد ثبت‌ها به‌تنهایی روش اجرا را مشخص نمی‌کند.',
    );
  if (a.portfolio && a.forecastRecord && !review.result)
    return feedback('pending', 'پس از ثبت نهایی، هدف فعلی و هزینه اجزا نیز بررسی می‌شوند.');
  if (a.portfolio && a.portfolio.rows.length > 1)
    return feedback(
      'combined',
      'نتیجه مربوط به کل هفته است. هر اقدام را با گروه مقایسه خودش یا در دوره جدا بسنج.',
    );
  return feedback(
    'promising',
    'هم‌زمان با اجرای برنامه، عدد بهتر شد و به هدف رسید. چه توضیح دیگری برای این تغییر وجود دارد؟',
  );
}

export function learn(history: Past[], focus: string, metric: string) {
  const rows = history.filter((a) => a.focus === focus && a.metric === metric).slice(0, 12);
  const groups = new Map<
    string,
    {
      action: string;
      unit: string;
      counter?: string;
      tactic?: string;
      period: string;
      target: number;
      threshold?: number;
      wins: number;
      trials: number;
      risks: number;
      blocked: boolean;
      reason: string;
    }
  >();
  const seen: { started: string; due: string }[] = [];
  const campaigns = new Set<string>();
  const exclusions = new Map<string, number>();
  const exclude = (why: string) => exclusions.set(why, (exclusions.get(why) ?? 0) + 1);
  for (const a of rows) {
    if (a.experiment || a.bundle || a.portfolio) {
      exclude('برنامه ترکیبی یا روزهای تصادفی، گزارش مستقل دارد');
      continue;
    }
    const technique = (a.counter ? (a.tactic ?? '') : a.action).trim().replace(/\s+/g, ' ');
    const key = JSON.stringify([a.counter ?? '', technique, a.unit]);
    const advice = reviewAdvice(a, a.review);
    let g = groups.get(key);
    if (!g) {
      const blocked = a.review.decision !== 'repeat' || advice.kind !== 'promising';
      g = {
        action: a.action,
        unit: a.unit,
        counter: a.counter,
        tactic: a.tactic,
        period: a.period,
        target: a.target,
        threshold: a.threshold,
        wins: 0,
        trials: 0,
        risks: 0,
        blocked,
        reason:
          a.review.decision !== 'repeat'
            ? 'در آخرین مرور، ادامه این روش را انتخاب نکردی.'
            : blocked
              ? advice.question
              : '',
      };
      groups.set(key, g);
    }
    if (a.counter && !technique) {
      exclude('روش اجرا مشخص نیست');
      continue;
    }
    if (!advice.final || a.done < a.target || a.review.disrupted?.trim()) {
      exclude(
        !advice.final ? 'داده نهایی کافی نیست' : a.done < a.target ? 'اجرای ناقص' : 'تغییر هم‌زمان شرایط',
      );
      continue;
    }
    if (a.period !== g.period || a.target !== g.target || a.threshold !== g.threshold) {
      exclude('مدت، تعداد یا حد مطلوب متفاوت');
      continue;
    }
    if (
      seen.some((v) => a.started <= v.due && a.due >= v.started) ||
      (a.review.campaign && campaigns.has(a.review.campaign.id))
    ) {
      exclude('دوره یا کمپین تکراری');
      continue;
    }
    if (advice.change == null && !advice.caution) {
      exclude('هزینه نامشخص');
      continue;
    }
    seen.push(a);
    if (a.review.campaign) campaigns.add(a.review.campaign.id);
    g.trials++;
    if (advice.caution || advice.conflict) {
      g.risks++;
      g.reason ||= advice.question;
    } else if (advice.kind === 'promising') g.wins++;
  }
  const methods = [...groups.values()]
    .filter((g) => g.trials > 0)
    .sort((a, b) => b.wins / b.trials - a.wins / a.trials || b.trials - a.trials);
  const preferred = methods.find(
    (g) => !g.blocked && g.trials >= 2 && g.risks === 0 && g.wins > g.trials / 2,
  );
  const avoid = methods.filter((g) => g.risks > 0 || (g.trials >= 2 && g.wins === 0));
  const excluded = rows.length - methods.reduce((n, m) => n + m.trials, 0);
  const reasons = [...exclusions].map(([label, n]) => label + ' · ' + fa(n));
  const summary = preferred
    ? 'در ' +
      fa(preferred.wins) +
      ' دوره از ' +
      fa(preferred.trials) +
      ' اجرای قابل مقایسه، عدد بهتر شد و به حد مطلوب رسید. این همراهی علت را ثابت نمی‌کند. تکرار محدود را بررسی کن.'
    : avoid[0]?.reason ||
      [...groups.values()].find((m) => m.blocked)?.reason ||
      'هنوز تجربه تکرارشده کافی برای ترجیح یک روش نداریم.';
  return { methods, preferred, avoid, excluded, reasons, summary };
}

export const followupOutcomes: Record<string, string> = {
  done: 'انجام شد',
  part: 'بخشی انجام شد',
  blocked: 'شروع نشد',
  waiting: 'هنوز موعد نرسیده',
};
export const checkDays: Record<string, string> = {
  '0': 'امروز',
  '1': 'فردا',
  '3': 'سه روز دیگر',
  '7': 'یک هفته دیگر',
};
export function followupDate(today: string, due: string, offset: string) {
  if (!Object.hasOwn(checkDays, offset)) throw new Error('موعد پیگیری معتبر نیست.');
  const date = plusDays(today, Number(offset));
  if (date > due) throw new Error('موعد پیگیری بعد از پایان برنامه است.');
  return date;
}
export function schedule(a: Plan, today: string) {
  if (today >= a.due) return { kind: 'final', date: a.due, label: 'مرور نهایی و تصمیم درباره ادامه' };
  const elapsed = Math.floor((Date.parse(today) - Date.parse(a.started)) / 86400000);
  const last = a.checks.find((c) => c.session && !c.automatic);
  const appointment = last?.session?.due;
  if (appointment && appointment <= today)
    return {
      kind: 'appointment',
      date: appointment,
      label: appointment < today ? 'قرار قبلی گذشته است · چه اتفاقی افتاد؟' : 'زمان بررسی قرار امروز',
    };
  const monthly = elapsed >= 30 ? plusDays(a.started, Math.floor(elapsed / 30) * 30) : null;
  if (monthly && (!last || last.day < monthly))
    return { kind: 'monthly', date: monthly, label: 'مرور ماهانه · کدام فرض را تغییر می‌دهی؟' };
  const weekly = elapsed >= 7 ? plusDays(a.started, Math.floor(elapsed / 7) * 7) : null;
  if (weekly && (!last || last.day < weekly))
    return { kind: 'weekly', date: weekly, label: 'مرور هفتگی · چه چیزی بهتر از انتظار پیش رفت؟' };
  const next = Math.min(7 - (elapsed % 7), 30 - (elapsed % 30));
  const date = plusDays(today, next);
  if (appointment && appointment <= date && appointment < a.due)
    return { kind: 'next', date: appointment, label: 'قرار بعدی من' };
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

export function sessionPrompt(seen: string[], obstacle: string, confidence: number, previous?: string) {
  if (obstacle === 'clarity' || obstacle === 'motivation') {
    const change = seen.includes(obstacle) || previous === 'blocked';
    if (change)
      return obstacle === 'clarity'
        ? 'کدام مرحله هنوز مبهم است؟ از مربی بخواه همان مرحله را با یک نمونه نشان دهد.'
        : 'این مانع تکرار شده. چه اقدام جایگزینی خودت برای همان هدف انتخاب می‌کنی؟';
    return (
      barriers[obstacle][1] +
      (confidence < 7 ? ' کوچک‌ترین قدم قابل انجام چیست؟' : ' گام بعدی را خودت انتخاب کن.')
    );
  }
  if (confidence < 7) return 'چه تغییری اقدام را کوچک‌تر می‌کند تا اطمینانت یک پله بیشتر شود؟';
  if (previous === 'blocked' && obstacle === 'none')
    return 'کدام بخش شروع را سخت کرد؟ کوچک‌ترین قدمی که خودت انتخاب می‌کنی چیست؟';
  if (previous === 'part' && obstacle === 'none')
    return 'کدام بخش انجام شد و چطور می‌توانی یک قدم دیگر برداری؟';
  if (previous === 'waiting') return 'پیش از رسیدن موعد، چه چیزی را می‌توانی آماده کنی؟';
  if (obstacle !== 'none' && seen.includes(obstacle))
    return 'این مانع تکرار شده. کدام قاعده کاری را می‌توانی عوض کنی؟';
  if (obstacle !== 'none') return barriers[obstacle][1] + ' از این پیشنهاد چه بخشی را انتخاب می‌کنی؟';
  return 'چه چیزی کمک کرد و کدام بخش را در نوبت بعد تکرار می‌کنی؟';
}
