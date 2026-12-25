import type { GoalStatus } from '../modules/goals';
import { revenuePath } from './revenue-path.mjs';
import { adapt, type Signals } from './growth-adaptation.ts';
import type { Journal } from '../modules/coaching';
import { barriers } from './coaching.mjs';
import { constraints } from './growth-dialog.ts';

export type Pulse = {
  signals?: Signals;
  day: string;
  stamp?: string;
  slots?: number;
  scanned?: number;
  cue: string;
  done: number;
  target: number | null;
  remaining: number | null;
  repeatBarrier: boolean;
  misses: number;
  recentCount: number;
  completed: number;
  lastChoice: string | null;
  goalEnd: string | null;
  goalStart: string | null;
  amount: number | null;
  isProfit: boolean;
  actual: number;
  salesCount: number;
  recent: number;
  previous: number;
  daysSold: number;
};
const fa = (n: number) => Math.round(n).toLocaleString('fa-IR');
const days = (b: string, a: string) => Math.round((Date.parse(b) - Date.parse(a)) / 86400000);
// A cached scan cannot decide today's gap. Reuse the same dated goal and ledger as the dashboard.
export function liveGoal(f: Pulse, g: GoalStatus, active: boolean): Pulse {
  if (f.day !== g.as_of) return f;
  const amount = g.revenue.target ?? g.goal?.target ?? null;
  const isProfit = g.revenue.target == null;
  const actual = isProfit ? g.profit_so_far : g.revenue.actual;
  const path = revenuePath(
    { actual, target: amount, weights: isProfit ? null : g.revenue.weights },
    g.days_elapsed,
    g.days_total,
  );
  let cue = f.cue;
  if (!active) {
    if (!amount) cue = 'goal';
    else if (days(g.month_end, f.day) <= 7) cue = 'renew';
    else if (!actual && (!f.salesCount || f.goalStart !== g.month_start)) cue = 'verify';
    else if (f.misses >= 2) cue = 'help';
    else if (f.lastChoice === 'adapt' || f.lastChoice === 'stop') cue = 'alternative';
    else cue = path?.shortfall ? 'gap' : f.lastChoice === 'repeat' ? 'repeat' : 'start';
  }
  return {
    ...f,
    amount,
    actual,
    isProfit,
    goalStart: g.month_start,
    goalEnd: g.month_end,
    cue,
    salesCount: actual ? Math.max(f.salesCount, 1) : f.salesCount,
  };
}

export function pulseAdvice(f: Pulse, j: Journal, analysisDay: string) {
  const a = j.active,
    p = j.profile,
    day = f.day,
    current = day === analysisDay;
  const hints: string[] = [];
  let heading = 'جلسه امروز',
    text = '',
    href = '/growth#commit',
    label = 'بررسی برنامه',
    draft = '',
    check = '';
  const latest = a?.checks.find((c) => !c.automatic);
  const barrier = latest?.barrier;
  const adaptive = f.signals ? adapt(f.signals, j, day, current) : undefined;
  const support = !!(f.repeatBarrier || f.misses >= 2 || adaptive?.repeat);
  let strategy = '',
    suggestedBarrier = '',
    scheduleLine = '';
  const previous = f.recentCount
    ? 'در ' +
      fa(f.recentCount) +
      ' مرور اخیر' +
      (a ? ' با همین موضوع' : '') +
      '، اجرای ' +
      fa(f.completed) +
      ' برنامه کامل بود.'
    : '';
  let cue = f.cue;
  if (!current) hints.push('تاریخ تحلیل با امروز متفاوت است. ابتدا تازگی ثبت‌ها را بررسی کن.');
  if (a) {
    const left = Math.max(0, a.target - a.done),
      remaining = days(a.due, day) + 1;
    const need = remaining > 0 ? Math.ceil(left / remaining) : 0;
    if (['daily', 'complete', 'help', 'adjust'].includes(cue)) {
      cue = !left
        ? 'complete'
        : support
          ? 'help'
          : a.done * (days(a.due, a.started) + 1) < days(day, a.started) * a.target
            ? 'adjust'
            : 'daily';
    }
    const questions: Record<string, [string, string]> = {
      review: [
        'مرور نهایی آماده است',
        'موعد گذشته است. شاهد نتیجه، هزینه و زمان واقعی را کنترل کن و درباره ادامه تصمیم بگیر.',
      ],
      final: ['آخرین روز تعهد', 'امروز ثبت‌ها را تکمیل کن. برای سنجش نهایی تا پایان روز صبر کن.'],
      appointment: ['زمان پیگیری قرار', 'چه بخشی از قرار قبلی اجرا شد و مانع بعدی چیست؟'],
      weekly: ['مرور هفتگی', 'این هفته کدام کار را تکرار می‌کنی و کدام مانع باید برطرف شود؟'],
      monthly: ['مرور ماهانه', 'با توجه به نتیجه‌های این ماه، کدام فرض برنامه را باید تغییر بدهی؟'],
      complete: [
        'حجم کار کامل شد',
        'تا زمان مرور، اثر کار را روی شاخص نتیجه پیگیری کن. اجرای کامل به‌تنهایی نشانه سود نیست.',
      ],
      help: ['نیاز به تغییر روش', 'پیش از افزایش حجم کار، روش جایگزین را بررسی کن.'],
      adjust: [
        'سرعت ثبت‌شده کمتر از برنامه است',
        'آیا کار انجام شده و ثبت نشده یا باید زمان‌بندی را عوض کنیم؟',
      ],
      daily: ['برنامه امروز', 'قدم بعدی را با زمان و ظرفیت امروز تطبیق بده.'],
    };
    [heading, text] = questions[cue] ?? questions.daily;
    if (remaining <= 0) {
      href = '/growth#pulse-review';
      label = 'بازبینی نتیجه';
    } else if (left) {
      const limits = constraints(p, day);
      const kind = a.counter;
      const restricted =
        limits.smsOnly ||
        limits.minutes === 0 ||
        p.minutes === 0 ||
        (kind === 'contacts' && limits.contacts) ||
        (kind === 'addons' && limits.addons);
      const standard =
        kind === 'contacts' ? (p.contactMinutes ?? 2) : kind === 'addons' ? (p.addonMinutes ?? 1) : 0;
      const per = Math.max(standard, adaptive?.per ?? 0);
      const cost = kind === 'contacts' ? (p.contactCost ?? 0) : kind === 'addons' ? (p.addonCost ?? 0) : 0;
      const cap = Math.min(
        need,
        per ? Math.floor(Math.min(p.minutes ?? 15, limits.minutes ?? Infinity) / per) : need,
        cost ? Math.floor(Math.min(p.dailyCash ?? 0, limits.budget ?? Infinity) / cost) : need,
      );
      hints.push(
        'مانده ' +
          fa(left) +
          ' ' +
          a.unit +
          ' در ' +
          fa(remaining) +
          ' روز. سهم حسابی امروز ' +
          fa(need) +
          ' است.',
      );
      const limited = restricted || a.bundle?.length || a.experiment || a.portfolio;
      if (limited || cap <= 0 || !current) {
        draft = 'امروز محدودیت‌ها و تقویم اجرا را با برنامه تطبیق می‌دهم.';
      } else if (barrier && barrier !== 'none' && Object.hasOwn(barriers, barrier)) {
        draft = 'امروز ابتدا مانع «' + barriers[barrier][0] + '» را با یک تغییر کوچک بررسی می‌کنم.';
      } else {
        draft =
          'امروز پس از بررسی ظرفیت، تا ' +
          fa(Math.min(cap, a.confidence < 7 ? 1 : cap)) +
          ' ' +
          a.unit +
          ' از برنامه را پیگیری می‌کنم.';
      }
      if (adaptive && current && !limited && cap <= 0) {
        scheduleLine = 'در سقف امروز ظرفیت کافی نیست. زمان یا بودجه فردا را پیش از پذیرش بررسی کن.';
      }
      if (adaptive && current && !limited && cap > 0) {
        const confidence = a.checks.find((c) => c.session)?.session?.confidence ?? a.confidence;
        const proposed = adaptive.investigate
          ? 0
          : Math.min(cap, confidence < 7 || adaptive.barrier || adaptive.smaller ? 1 : cap);
        const after = left - proposed;
        scheduleLine =
          'پیشنهاد امروز · ' +
          fa(proposed) +
          ' ' +
          a.unit +
          ' از تعهد اصلی' +
          (remaining > 1
            ? ' · از فردا روزانه حدود ' + fa(Math.ceil(after / (remaining - 1))) + ' ' + a.unit
            : after
              ? ' · ' + fa(after) + ' مورد در معرض عقب‌ماندگی'
              : '');
        if (remaining > 1 && per > 0 && Math.ceil(after / (remaining - 1)) * per > (p.minutes ?? 15))
          scheduleLine += ' · با زمان عادی تیم، تکمیل به‌موقع در خطر است.';
        if (adaptive.per > standard) scheduleLine += ' · زمان هر واحد با سابقه واقعی تعدیل شد.';
        if (adaptive.draft) {
          draft =
            adaptive.draft + (proposed ? ' سپس ' + fa(proposed) + ' ' + a.unit + ' را امتحان می‌کنم.' : '');
          strategy = adaptive.strategy;
          suggestedBarrier = adaptive.barrier;
          if (['adjust', 'help', 'daily'].includes(cue)) {
            heading = adaptive.freeze
              ? 'بازطراحی روش اجرا'
              : adaptive.change
                ? 'بازبینی تغییر شرایط فروش'
                : 'بازبینی مانع اجرا';
            text = adaptive.next || 'پیش از ادامه، علت شروع نشدن قرارها را بررسی کن.';
          }
        } else if (confidence !== a.confidence) {
          draft =
            'امروز پس از بررسی ظرفیت، تا ' + fa(proposed) + ' ' + a.unit + ' از برنامه را پیگیری می‌کنم.';
        }
      }
      if ((a.checks.find((c) => c.session)?.session?.confidence ?? a.confidence) < 7)
        hints.push('آخرین اطمینان ثبت‌شده پایین بود. پیش از گسترش، امکان اجرای یک گام را بررسی کن.');
      if (!adaptive && barrier && barrier !== 'none' && Object.hasOwn(barriers, barrier))
        hints.push('مانع ثبت‌شده · ' + barriers[barrier].join(' — '));
      check =
        remaining > 1
          ? strategy ||
            support ||
            cue === 'adjust' ||
            (a.checks.find((c) => c.session)?.session?.confidence ?? a.confidence) < 7
            ? '1'
            : remaining > 3
              ? '3'
              : '1'
          : '0';
      href = '/growth#pulse-follow';
      label = 'بازبینی قرار پیشنهادی';
    }
  } else if (!current || cue === 'verify') {
    heading = 'ابتدا کیفیت داده';
    text = 'فروش ثبت‌شده و تاریخ آخرین همگام‌سازی را با صندوق تطبیق بده.';
    label = 'جلسه کیفیت داده';
  } else if (cue === 'renew' || cue === 'goal') {
    heading = cue === 'renew' ? 'زمان بازبینی هدف بعدی' : 'تعیین هدف دوره';
    href = '/goal';
    label = 'انتخاب هدف';
    if (f.daysSold >= 16 && f.previous > 0 && f.recent > 0) {
      const base = Math.min(f.recent, f.previous);
      text =
        'برای ۹۰ روز آینده، مبنای محتاطانه درآمد کالا حدود ' +
        fa((base * 90) / 28) +
        ' تومان است. مبنا، فروش کمتر از دو بازه ۲۸ روزه اخیر است. فصل، قیمت و تعداد روزهای دوره را قبل از ثبت بررسی کن.';
    } else
      text =
        'برای برآورد دوره بعد دو بازه ۲۸ روزه با فروش مثبت و دست‌کم ۱۶ روز فروش در مجموع لازم است. هدف را با ظرفیت خودت تعیین کن.';
  } else if (cue === 'alternative' || cue === 'help') {
    heading = 'انتخاب یک روش دیگر';
    text = 'نتیجه قبلی را مرور کن و یک گزینه متفاوت را با همان منابع مقایسه کن.';
    href = '/growth#action-board';
    label = 'مقایسه گزینه‌ها';
  } else if (cue === 'gap') {
    heading = 'مانده تا سهم پایان امروز';
    text = 'برنامه جبران را پیش از پذیرش با ظرفیت امروز مقایسه کن.';
    href = '/growth#daily';
    label = 'بررسی جبران امروز';
  } else {
    text =
      cue === 'repeat'
        ? 'در مرور قبلی ادامه را انتخاب کردی. یک تکرار کوچک با همان شاخص طراحی کن.'
        : 'از بین پیشنهادهای امروز، یک اقدام قابل اندازه‌گیری انتخاب کن.';
    label = 'شروع جلسه';
  }
  if (
    adaptive &&
    !a &&
    current &&
    !['goal', 'renew', 'verify'].includes(cue) &&
    (adaptive.freeze || adaptive.change)
  ) {
    heading = 'پیش از انتخاب روش هفته';
    text = adaptive.draft;
    href = '/growth#action-board';
    label = 'بازبینی گزینه‌ها';
  }
  if (current && f.amount && f.goalEnd && f.goalStart && f.salesCount) {
    const remaining = days(f.goalEnd, day) + 1;
    const gap = Math.max(0, f.amount - f.actual);
    if (remaining > 0)
      hints.push(
        (f.isProfit ? 'سود' : 'درآمد') +
          ' باقی‌مانده تا هدف ' +
          fa(gap) +
          ' تومان · میانگین لازم از اکنون با احتساب امروز ' +
          fa(gap / remaining) +
          ' تومان در روز.',
      );
  }
  if (previous) hints.push(previous);
  if (support)
    hints.push(
      f.repeatBarrier
        ? 'همان مانع دست‌کم دو بار در سه پیگیری اخیر ثبت شد.'
        : 'در مرورهای اخیر دست‌کم دو مورد اجرا ناقص بود یا تصمیم به تغییر یا توقف گرفتی.',
    );
  return {
    heading,
    text,
    href,
    label,
    draft,
    check,
    hints,
    support,
    cue,
    strategy,
    suggestedBarrier,
    scheduleLine,
    reasons: adaptive?.notes ?? [],
    next: adaptive?.next,
    market: adaptive?.change,
  };
}
