import type { Journal, Past, Plan } from '../modules/coaching';
import { barriers, tracks, plusDays } from './coaching.mjs';
import { reviewAdvice } from './growth-review.ts';
import { work } from './growth-target.ts';
const fa = (n: number) => n.toLocaleString('fa-IR');
export const habits = {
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
export function observedPractice(a: Past) {
  const h = a.practice?.key;
  if (!h || a.review.practiceResult !== 'applied' || !a.review.practiceProof?.trim()) return false;
  if (h === 'consistency') return a.checks.some((c) => !c.automatic);
  if (h === 'evidence' || h === 'fit') return !!a.review.reflection?.trim() && !!(a.hypothesis || a.reality);
  return a.done > 0;
}
export function managerCycle(j: Journal, focus: string, today: string) {
  const past = j.history.filter((h) => h.closed >= plusDays(today, -89) && h.closed <= today);
  const recent = past.slice(0, 6),
    current = j.active;
  const same = past.filter((x) => x.focus === focus);
  const done = recent.filter((a) => a.done >= a.target).length;
  const confident = recent.filter((a) => a.confidence >= 8 && a.done < a.target).length;
  const barriersSeen = recent.flatMap((a) => [
    ...new Set(a.checks.filter((c) => !c.automatic && c.barrier !== 'none').map((c) => c.barrier)),
  ]);
  const repeated = barriersSeen.find((k) => barriersSeen.filter((b) => b === k).length >= 2);
  const previous = same[0],
    last = past[0];
  const stuck = last?.practice && ['partial', 'miss'].includes(last.review.practiceResult ?? '');
  const obstacle = current?.checks.find((c) => !c.automatic && c.barrier !== 'none')?.barrier ?? repeated;
  let key: Habit =
    obstacle && Object.hasOwn(habits, obstacle)
      ? (obstacle as Habit)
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
  const successes = history.filter(observedPractice).length;
  const session = current?.checks.find((c) => c.session)?.session;
  const low = (session?.confidence ?? current?.confidence ?? last?.confidence ?? 10) < 7;
  const exception = session?.exception || history.find(observedPractice)?.review.practiceProof;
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
  const smaller = low || confident >= 2 || !!repeated || !!stuck;
  const latestResult = last ? reviewAdvice(last, last.review) : null;
  const rethink = last && (latestResult?.conflict || latestResult?.caution || last.review.decision !== 'repeat');
  const prompt = [
    why,
    smaller ? 'با یک گام کوچک شروع کن.' : '',
    habits[key][1],
    exception ? 'تجربه قبلی خودت «' + exception + '».' : '',
    next ? 'قرار قبلی تو «' + next + '».' : '',
    question,
  ]
    .filter(Boolean)
    .join(' ');
  return {
    key,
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
          latest: entries[0]?.review.practiceProof,
        };
      })
      .filter((v) => v.n > 0),
  };
}
export function cycleStats(history: Past[], today: string) {
  const recent = history.filter((h) => h.closed >= plusDays(today, -89) && h.closed <= today);
  const paired = recent.map((h) => h.review.impact).filter((r) => r?.kind === 'paired');
  const verified = paired.filter((r) => r?.status === 'gain' || r?.status === 'loss');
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
