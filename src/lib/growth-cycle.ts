import type { Journal, Past, Plan } from '../modules/coaching';
import { barriers, tracks, plusDays } from './coaching.mjs';
import { reviewAdvice } from './growth-review.ts';
import { work } from './growth-target.ts';
const fa = (n: number) => n.toLocaleString('fa-IR');
export const habits = {
  clarity: [
    'شفاف‌کردن کار',
    'یک نمونه را قدم‌به‌قدم اجرا کن و نتیجه قابل مشاهده‌اش را در پیگیری بنویس.',
    'چه چیزی نشان می‌دهد این کار واقعاً تمام شده؟',
  ],
  motivation: [
    'انتخاب آگاهانه',
    'یک دلیل شخصی برای اقدام و یک قدم کوچک انتخاب کن. بعد از اجرا دلیل ادامه یا تغییر را ثبت کن.',
    'اگر مجبور نبودی این اقدام را انجام دهی، کدام بخش آن برایت ارزش داشت؟',
  ],
  evidence: [
    'تصمیم با شواهد',
    'قبل از شروع، یک عدد و نشانه رد فرض را بنویس. بعد از اجرا نتیجه را با آن مقایسه کن.',
    'کدام مشاهده می‌تواند نظرت را عوض کند؟',
  ],
  time: [
    'مدیریت زمان',
    'بعد از اولین فاکتور، کوچک‌ترین بخش تعهد را اجرا و نتیجه را ثبت کن.',
    'کدام کار را حذف یا کوتاه می‌کنی تا جا برای این اقدام باز شود؟',
  ],
  staff: [
    'تفویض اختیار',
    'یک کار، یک مسئول، یک موعد و یک معیار تحویل مشخص کن. از مسئول بخواه معیار را با زبان خودش بگوید.',
    'چه بخشی را بدون دخالت مستقیم خودت می‌توانی بسپاری؟',
  ],
  worry: [
    'گفت‌وگو با مشتری',
    'با اجازه مشتری یک سؤال باز بپرس. پاسخ منفی را محترمانه بپذیر و دلیل را بدون نام ثبت کن.',
    'در کدام گفت‌وگوی قبلی راحت‌تر بودی و چرا؟',
  ],
  skills: [
    'تمرین روش',
    'روش را یک بار در نقش مشتری تمرین کن و یک جمله را با توجه به بازخورد تغییر بده.',
    'کدام بخش اجرا بیشترین تمرین را می‌خواهد؟',
  ],
  money: [
    'انضباط هزینه',
    'قبل از تخفیف، سود هر فاکتور را در دو حالت با تخفیف و بدون آن بررسی کن.',
    'با چه هزینه‌ای ادامه کار توجیهش را از دست می‌دهد؟',
  ],
  stock: [
    'کنترل موجودی',
    'یک تقاضای از دست رفته را با موجودی واقعی همان قلم و زمان تأمین تطبیق بده.',
    'کدام کالا بیشترین درخواست بی‌پاسخ را دارد؟',
  ],
  fit: [
    'بازنگری فرض',
    'یک توضیح رقیب برای نتیجه بنویس و فقط یک عامل را در آزمایش بعد تغییر بده.',
    'اگر فرض اول اشتباه باشد چه توضیح دیگری داری؟',
  ],
  consistency: [
    'پیگیری منظم',
    'در میانه برنامه یک بررسی کوتاه انجام بده و اختلاف پیشرفت با تعهد را ثبت کن.',
    'چه نشانه‌ای به تو یادآوری می‌کند که وقت پیگیری است؟',
  ],
} as const;
export type Habit = keyof typeof habits;
export const practiceResults = {
  applied: 'انجام شد و شاهد دارم',
  partial: 'بخشی انجام شد',
  miss: 'انجام نشد',
  unknown: 'هنوز بررسی نکردم',
};
function normalize(s = '') {
  return s
    .normalize('NFKC')
    .replace(/[يى]/g, 'ی')
    .replace(/ك/g, 'ک')
    .replace(/[\p{M}ـ]/gu, '')
    .replace(/[^\p{L}]+/gu, ' ')
    .trim();
}
export function substantialProof(text?: string) {
  text = normalize(text);
  if (
    /انجام\s*ن(?:داد|شد)|هیچ کاری|کاری نکرد|نکردم|نشد|نتوانستم|نتونستم|پیگیری نکرد|نرسیدم|اجرا نشد|فراموش کردم|تماس نگرفت|ثبت نکرد/.test(
      text,
    )
  )
    return false;
  if (/^(انجام شد|ثبت شد|بله|تمام شد|تایید شد|خوب بود|انجام دادم)$/.test(text?.trim() ?? '')) return false;
  const words = text?.normalize('NFKC').match(/[\p{L}\p{N}]+/gu) ?? [];
  return (
    new Set(words).size >= 2 &&
    (words.join('').match(/\p{L}/gu)?.length ?? 0) >= 6 &&
    new Set(words.join('')).size >= 4
  );
}
export function observedPractice(a: Past) {
  const h = a.practice?.key;
  if (
    !h ||
    !!a.review.disrupted ||
    a.review.practiceResult !== 'applied' ||
    !substantialProof(a.review.practiceProof) ||
    !(a.target > 0 && a.done >= a.target)
  )
    return false;
  if (
    a.bundle?.length &&
    !a.bundle.every((l, i) => (a.review.progress?.[i] ?? a.progress?.[i] ?? 0) >= l.count)
  )
    return false;
  if (h === 'consistency') return a.checks.some((c) => !c.automatic);
  if (h === 'evidence' || h === 'fit')
    return substantialProof(a.review.reflection) && !!(a.hypothesis || a.reality);
  return true;
}
// Event counts support execution, never a claim that a person has mastered a skill.
export function practiceEvidence(a: Past) {
  if (!observedPractice(a) || a.review.disrupted) return false;
  const checks = a.checks.filter((c) => !c.automatic && c.day >= a.started && c.day <= a.due);
  const dated = checks.some((c) => c.done >= a.target);
  const measured =
    !!a.counter &&
    (a.review.linked?.some((l) => l.key === a.counter && l.n >= a.target) ||
      (a.events != null && a.events >= a.target));
  switch (a.practice!.key) {
    case 'money':
      return (
        !!a.review.finalDay?.costsKnown &&
        !!measured &&
        (a.review.extraCost != null || a.review.impact?.cost != null || a.assignment?.cost != null)
      );
    case 'fit':
    case 'evidence':
      return (
        !!a.disproof?.trim() &&
        a.review.observation?.asOf === a.due &&
        a.review.observation?.reliable &&
        a.review.observation.amount != null
      );
    case 'consistency':
      return checks.some((c) => c.day < a.due) && !!(dated || measured);
    case 'staff':
      return !!a.responsible?.trim() && dated && checks.some((c) => substantialProof(c.note));
    case 'time':
      return !!(dated || measured) && a.closed >= a.due;
    case 'stock':
      return a.origin?.id === 'stock' && !!a.review.revisedCause && !!(dated || measured);
    case 'worry':
      return a.counter === 'contacts' && !!measured;
    case 'motivation':
      return (
        !!(dated || measured) &&
        checks.some((c) => c.session?.previous === 'done' && substantialProof(c.session.exception))
      );
    case 'clarity':
    case 'skills':
      return checks.some((c) => substantialProof(c.note)) && !!(dated || measured);
  }
}
export function skillProgress(items: Past[]) {
  const proof = new Set<string>(),
    dates = new Set<string>();
  const supported = items.filter((a) => {
    const k = normalize(a.review.practiceProof).replace(/ /g, '');
    if (!practiceEvidence(a) || dates.has(a.due) || !k || proof.has(k)) return false;
    dates.add(a.due);
    proof.add(k);
    return true;
  });
  // A reused proof must not be assigned to whichever assessment happens
  // to come first. Do not compare overlapping or duplicate windows.
  const window = items.slice(0, 6);
  const claims = window
    .filter(practiceEvidence)
    .map((a) => normalize(a.review.practiceProof).replace(/ /g, ''));
  const comparable =
    window.length === 6 &&
    !window.some((a) => a.review.disrupted) &&
    new Set(claims).size === claims.length &&
    window.every((a, i) => a.started <= a.due && a.due <= a.closed && (!i || a.due < window[i - 1].started));
  const recent = items.slice(0, 3),
    prior = items.slice(3, 6);
  const rate = (g: Past[]) => g.filter((x) => supported.includes(x)).length / g.length;
  return {
    supported: supported.length,
    change: comparable ? Math.round(100 * (rate(recent) - rate(prior))) : null,
  };
}
export function patterns(history: Past[], today: string) {
  const seen = new Set<string>();
  const recent = history
    .filter((p) => {
      if (
        !p.started ||
        !p.due ||
        p.closed > today ||
        p.closed < plusDays(today, -89) ||
        p.review.disrupted ||
        seen.has(p.due)
      )
        return false;
      seen.add(p.due);
      return true;
    })
    .slice(0, 8);
  const signals: { habit: Habit; reason: string; exercise: string; n: number }[] = [];
  const add = (habit: Habit, reason: string, exercise: string, predicate: (p: Past) => boolean) => {
    const matches = recent.filter(predicate);
    if (matches.length >= 2 && recent.slice(0, 3).some(predicate))
      signals.push({ habit, reason, exercise, n: matches.length });
  };
  add(
    'time',
    'اطمینان بالا همراه با اجرای ناقص',
    'برای نوبت بعد تعداد را نصف کن، زمان شروع را ثبت کن و در موعد، تعداد واقعی را بسنج.',
    (p) => p.confidence >= 8 && p.done < p.target,
  );
  add(
    'consistency',
    'عبور از موعد با تعهد ناقص',
    'یک پیگیری در نیمه راه تنظیم کن و اختلاف تعداد واقعی با برنامه را ثبت کن.',
    (p) => p.closed > p.due && p.done < p.target,
  );
  add(
    'money',
    'افت سود در مرورهای تخفیف',
    'برای سه فاکتور، سود قبل و بعد از تخفیف و دلیل هر تخفیف را بنویس.',
    (p) => p.focus === 'margin' && p.origin?.id === 'margin' && reviewAdvice(p, p.review).caution,
  );
  add(
    'worry',
    'نگرانی ثبت‌شده در پیگیری مشتری',
    'با اجازه یک مشتری گفتگو کن و نتیجه را بدون اطلاعات شخصی ثبت کن.',
    (p) => p.counter === 'contacts' && p.checks.some((c) => !c.automatic && c.barrier === 'worry'),
  );
  add(
    'staff',
    'مانع تکراری در اجرای تیم',
    'یک مسئول و موعد تحویل تعیین کن و نتیجه را در همان روز با او مرور کن.',
    (p) =>
      p.focus === 'team' && p.done < p.target && p.checks.some((c) => !c.automatic && c.barrier === 'staff'),
  );
  const same = recent[0];
  if (same && (same.tactic || same.action))
    add(
      'fit',
      'تکرار یک روش پس از نتیجه نامطلوب',
      'پیش از تکرار، یک فرض جایگزین و شرط توقف بنویس. فقط یک عامل را تغییر بده.',
      (p) =>
        p.focus === same.focus &&
        (p.tactic || p.action) === (same.tactic || same.action) &&
        p.review.decision === 'repeat' &&
        p.done >= p.target &&
        ['loss', 'miss'].includes(reviewAdvice(p, p.review).kind),
    );
  return signals.sort((a, b) => b.n - a.n);
}
export function managerCycle(j: Journal, focus: string, today: string) {
  const past = j.history.filter(
    (h, i, list) =>
      !h.review.disrupted &&
      !list
        .slice(0, i)
        .some((other) => !other.review.disrupted && h.started <= other.due && h.due >= other.started) &&
      h.closed >= plusDays(today, -89) &&
      h.closed <= today,
  );
  const recent = past.slice(0, 6),
    current = j.active;
  const same = past.filter((x) => x.focus === focus);
  const observations = patterns(past, today);
  const done = recent.filter((a) => a.done >= a.target).length;
  const confident = recent.filter((a) => a.confidence >= 8 && a.done < a.target).length;
  const barriersSeen = recent.flatMap((a) => [
    ...new Set(a.checks.filter((c) => !c.automatic && c.barrier !== 'none').map((c) => c.barrier)),
  ]);
  const repeated = barriersSeen.find((k) => barriersSeen.filter((b) => b === k).length >= 2);
  const previous = same[0],
    last = past[0];
  const stuck = last?.practice && ['partial', 'miss'].includes(last.review.practiceResult ?? '');
  // Prefer a recent explicit answer to an inferred pattern. A resolved barrier
  // does not carry forward indefinitely.
  const response =
    current?.checks.find((c) => !c.automatic) ??
    (last?.focus === focus ? last.checks.find((c) => !c.automatic) : undefined);
  const obstacle = response?.barrier === 'none' ? undefined : response?.barrier || repeated;
  let key: Habit =
    obstacle && Object.hasOwn(habits, obstacle)
      ? (obstacle as Habit)
      : observations.length
        ? observations[0].habit
        : confident >= 2
          ? 'time'
          : stuck
            ? last.practice!.key
            : previous?.review.decision === 'adapt' || previous?.review.impact?.status === 'loss'
              ? 'fit'
              : previous && !previous.checks.some((c) => !c.automatic)
                ? 'consistency'
                : focus === 'team'
                  ? 'staff'
                  : focus === 'margin'
                    ? 'money'
                    : focus === 'stock'
                      ? 'stock'
                      : (j.profile.skills?.[focus] ?? 0) < 2
                        ? 'skills'
                        : 'evidence';
  if (key === 'staff' && (j.profile.team ?? 1) < 2) key = 'time';
  const history = past.filter(
    (a) => a.practice?.key === key && a.review.practiceResult && a.review.practiceResult !== 'unknown',
  );
  const successes = skillProgress(history).supported;
  const session = current?.checks.find((c) => c.session)?.session;
  const low = (session?.confidence ?? current?.confidence ?? last?.confidence ?? 10) < 7;
  const exception = session?.exception || history.find(practiceEvidence)?.review.practiceProof;
  const question = low
    ? 'چه تغییری اطمینانت را یک درجه بالاتر می‌برد؟'
    : successes >= 2
      ? 'کدام فرض قبلی را با این تجربه تغییر می‌دهی و از کجا می‌فهمی روش جدید بهتر است؟'
      : habits[key][2];
  const why =
    obstacle && barriers[obstacle]
      ? 'مانع ثبت‌شده · ' + barriers[obstacle][0]
      : confident >= 2
        ? 'اطمینان بالا بود اما حداقل دو تعهد کامل نشد.'
        : stuck
          ? 'تمرین قبلی هنوز کامل نشده است.'
          : 'تمرکز روی ' + tracks[focus][0];
  const next = last?.review.nextPractice;
  const matched = observations.find((o) => o.habit === key);
  const smaller = !!matched || low || confident >= 2 || !!repeated || !!stuck;
  const latestResult = last ? reviewAdvice(last, last.review) : null;
  const rethink =
    last && (latestResult?.conflict || latestResult?.caution || last.review.decision !== 'repeat');
  const prompt = [
    why,
    smaller ? 'با یک گام کوچک شروع کن.' : '',
    matched ? matched.reason + ' · ' + matched.exercise : habits[key][1],
    exception ? 'تجربه قبلی خودت «' + exception + '».' : '',
    next ? 'قرار قبلی تو «' + next + '».' : '',
    question,
  ]
    .filter(Boolean)
    .join(' ');
  return {
    key,
    observations,
    task: matched?.exercise ?? habits[key][1],
    why,
    smaller,
    question,
    successes,
    count: history.length,
    prompt,
    summary: recent.length
      ? 'اجرای کامل ' + fa(done) + ' از ' + fa(recent.length) + ' تعهد اخیر.'
      : 'هنوز تعهد بسته‌شده‌ای برای مقایسه نداریم.',
    change: rethink ? 'قبل از تکرار، روش و فرض قبلی را بازبینی کن.' : '',
    trend: Object.entries(habits)
      .map(([id, [label]]) => {
        const entries = past.filter(
          (p) => p.practice?.key === id && p.review.practiceResult && p.review.practiceResult !== 'unknown',
        );
        return {
          label,
          n: entries.length,
          met: entries.filter(observedPractice).length,
          ...skillProgress(entries),
          latest: entries[0]?.review.practiceProof,
        };
      })
      .filter((v) => v.n > 0),
  };
}
export function cycleStats(history: Past[], today: string) {
  const recent = history.filter((h) => h.closed >= plusDays(today, -89) && h.closed <= today);
  const paired = recent.map((h) => h.review.impact).filter((r) => r?.kind === 'paired');
  const verified = paired.filter((r) => r?.protocol === 2 && (r.status === 'gain' || r.status === 'loss'));
  const days = recent.filter(
    (h) =>
      h.review.finalDay?.costsKnown &&
      h.baseline.pace &&
      h.review.result?.pace &&
      h.baseline.pace.target === h.review.result.pace.target &&
      h.baseline.pace.profitGoal === h.review.result.pace.profitGoal &&
      h.baseline.pace.start === h.review.result.pace.start &&
      h.review.finalDay.salesGap !== undefined,
  );
  return {
    reviews: recent.length,
    executed: recent.filter((a) => a.done >= a.target).length,
    days: days.length,
    met: days.filter((h) => !h.review.finalDay?.salesGap && !h.review.finalDay?.profitGap).length,
    trials: paired.length,
    verified: verified.length,
    latest: verified[0],
  };
}
export function cycleAdvice(a: Plan) {
  return a.assignment ? work[a.assignment.key].title : a.tactic || a.action;
}
