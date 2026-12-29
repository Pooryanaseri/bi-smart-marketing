import { economy, resources, aims } from './discovery.ts';
import { priorities, causes, proofs, readiness, methods } from './cycle.ts';
import { toLatinDigits } from '../../lib/digits.mjs';
import { barriers } from '../acquisition/launch.ts';
export const models = {
  repeat: 'خرید پرتکرار',
  periodic: 'مراجعه دوره‌ای',
  rare: 'خرید کم‌تکرار',
  once: 'یک‌بار خرید',
  project: 'پروژه یا قرارداد',
  credit: 'اقساطی',
  booking: 'خدمت نوبتی',
  unknown: 'هنوز مشخص نیست',
};
export const channels = {
  shop: 'حضوری',
  web: 'آنلاین',
  referral: 'معرفی همکار یا مشتری',
  mixed: 'ترکیبی',
  unknown: 'نامشخص',
};
export const budgets = { none: 'فقط بدون هزینه', approval: 'هزینه فقط پس از تأیید مالک' };
function pick<T extends Record<string, string>>(form: FormData, key: string, list: T) {
  const v = String(form.get(key));
  if (!Object.hasOwn(list, v)) throw Error('گزینه‌های جلسه را بررسی کن.');
  return v as keyof T & string;
}
export function interview(form: FormData) {
  const model = pick(form, 'model', models),
    channel = pick(form, 'channel', channels),
    budget = pick(form, 'budget', budgets),
    initial = pick(form, 'barrier', barriers);
  function count(key: string, max = 100000) {
    const raw = toLatinDigits(String(form.get(key) ?? ''))
      .trim()
      .replace(/[,٬]/g, '');
    if (!raw) return null;
    if (!/^\d+$/.test(raw) || Number(raw) > max) throw Error('اطلاعات عددی جلسه را بررسی کن.');
    return Number(raw);
  }
  const duration = count('duration', 365) ?? 30;
  if (duration < 30) throw Error('دوره باید ۳۰ تا ۳۶۵ روز باشد.');
  const visits = count('visits'),
    purchases = count('purchases'),
    buyers = count('buyers'),
    days = count('days', duration),
    ticket = count('ticket', 1e13),
    cycle = count('cycle', 365);
  if (
    (visits != null && purchases != null && purchases > visits) ||
    (buyers != null && purchases != null && purchases > buyers) ||
    days === 0 ||
    buyers === 0 ||
    ticket === 0 ||
    cycle === 0
  )
    throw Error('تعداد خریداران، مراجعه، ظرفیت و روزها با هم سازگار نیستند.');
  const product = String(form.get('product') ?? '').trim();
  if (product.length > 60 || (!product && form.get('version') !== '95'))
    throw Error('نام یک محصول یا خدمت را بنویس.');
  const slow = ['rare', 'once', 'project', 'credit'].includes(model) || (cycle ?? 0) > 14;
  function note(key: string) {
    const value = String(form.get(key) ?? '').trim();
    if (value.length > 100) throw Error('هر پاسخ را در صد نویسه خلاصه کن.');
    return value;
  }
  const coach = form.has('coach') ? pick(form, 'coach', barriers) : 'unknown';
  function option<T extends Record<string, string>>(key: string, list: T, fallback: keyof T & string) {
    return form.has(key) ? pick(form, key, list) : fallback;
  }
  const priority = option('priority', priorities, 'unknown'),
    cause = option('cause', causes, 'unknown'),
    proof = option('proof', proofs, 'guess');
  const reported =
    initial === 'unknown' && Object.hasOwn(barriers, priority)
      ? (priority as keyof typeof barriers)
      : initial;
  const reviewDays = count('reviewDays', 28) ?? (slow ? 14 : 7);
  if (!reviewDays) throw Error('مرور باید بین یک تا ۲۸ روز باشد.');
  const guided = form.get('version') === '95';
  const version93 = guided || form.get('version') === '93';
  const previousVisits = count('previousVisits'),
    previousPurchases = count('previousPurchases');
  if (
    (previousVisits == null) !== (previousPurchases == null) ||
    previousVisits === 0 ||
    (previousPurchases ?? 0) > (previousVisits ?? 0)
  )
    throw Error('برای مقایسه، مراجعه و خرید دوره مشابه را با هم بنویسید یا هر دو را خالی بگذارید.');
  const evidence: keyof typeof barriers =
    buyers != null && buyers === purchases
      ? 'full'
      : visits === 0
        ? 'reach'
        : !slow &&
            visits != null &&
            purchases != null &&
            (version93
              ? previousVisits != null &&
                previousPurchases != null &&
                purchases * previousVisits < previousPurchases * visits
              : visits >= 10 && purchases * 5 < visits)
          ? 'convert'
          : purchases != null && buyers != null && purchases < buyers && visits === purchases
            ? 'reach'
            : 'unknown';
  const barrier =
    reported === 'full' || coach === 'full'
      ? 'full'
      : evidence !== 'unknown'
        ? evidence
        : coach !== 'unknown'
          ? coach
          : reported;
  const conflict = new Set([coach, reported, evidence].filter((x) => x !== 'unknown')).size > 1;
  return {
    nextMeeting: String(form.get('nextMeeting') ?? '').trim(),
    nextTime: String(form.get('nextTime') ?? '').trim(),
    nextChannel: option(
      'nextChannel',
      { phone: 'تلفنی', visit: 'حضوری', online: 'آنلاین با ابزار بیرونی' },
      'phone',
    ),
    depth: option('depth', { quick: 'سریع', standard: 'استاندارد', deep: 'عمیق' }, 'standard'),
    branch: note('branch'),
    constraint: note('constraint'),
    comparison: note('comparison'),
    guided,
    aim: option('aim', aims, 'unknown'),
    alternative: option('alternative', causes, 'unknown'),
    distinction: note('distinction'),
    economy: option('economy', economy, 'unknown'),
    moneyNote: note('moneyNote'),
    resources: option('resources', resources, 'unknown'),
    branchScope: note('branchScope'),
    explicitReview: !!String(form.get('reviewDays') ?? '').trim(),
    version93,
    previousVisits,
    previousPurchases,
    priority,
    cause,
    proof,
    reviewDays,
    concern: note('concern'),
    outcome: note('outcome'),
    example: note('example'),
    reason: note('reason'),
    test: note('test'),
    changed: note('changed'),
    learning: note('learning'),
    reviewRequired: form.get('reviewRequired') === 'yes',
    readiness: option('readiness', readiness, 'unknown'),
    action: option('action', methods, 'none'),
    historyBad: option('historyBad', methods, 'none'),
    historyGood: option('historyGood', methods, 'none'),
    confirmed: form.get('confirmed') === 'yes',
    duration,
    coach,
    evidence,
    conflict,
    auto: form.get('auto') === 'yes',
    audience: note('audience'),
    need: note('need'),
    advantage: note('advantage'),
    competitor: note('competitor'),
    worked: note('worked'),
    failed: note('failed'),
    detail: note('detail'),
    complement: note('complement'),
    publicPrice: count('publicPrice', 1e13),
    source: note('source'),
    responsible: note('responsible'),
    stockLimit: note('stockLimit'),
    restriction: note('restriction'),
    peak: note('peak'),
    evidenceSource: note('evidenceSource'),
    product,
    model,
    channel,
    budget,
    reported,
    barrier,
    visits,
    purchases,
    buyers,
    days,
    ticket,
    slow,
    cycle,
  };
}
export type Answers = ReturnType<typeof interview>;
