import type { Answers } from './interview';
import type { PoolClient } from 'pg';
import { failedBefore, methods, priorities, causes } from './cycle.ts';
export const phases = {
  draft: 'پیش‌نویس',
  incomplete: 'شناخت ناقص',
  check: 'نیازمند بررسی',
  ready: 'آماده توافق',
  completed: 'تکمیل‌شده',
  running: 'در حال اجرا',
  reviewed: 'ارزیابی‌شده',
};
export type Phase = keyof typeof phases;
export const economy = {
  unknown: 'هنوز نمی‌دانیم',
  room: 'جا برای فروش بیشتر داریم',
  cash: 'پول دیر می‌رسد یا هزینه بالاست',
  stock: 'سرمایه در کالا مانده',
  full: 'توان تحویل بیشتر نداریم',
};
export const resources = {
  unknown: 'هنوز مشخص نیست',
  available: 'آماده اجرا',
  limited: 'فقط کار ساده و بدون هزینه',
  blocked: 'زمان، نفر یا موجودی نداریم',
};
export const aims = {
  unknown: 'ثبت اولین شاهد',
  reach: 'اولین درخواست یا فروش',
  convert: 'پیشرفت متقاضی یا خرید',
  basket: 'خرید چندقلمی',
  return: 'ثبت موعد یا بازگشت مشتری',
  stock: 'پذیرش جایگزین یا تأمین',
  full: 'رفع محدودیت ظرفیت',
  cash: 'روشن شدن شکاف هزینه و وصول',
  team: 'رفع مانع اجرای سفارش',
};
export const choices: Record<keyof typeof priorities, (keyof typeof methods)[]> = {
  unknown: ['capture', 'listen', 'review'],
  reach: ['display', 'intro', 'source', 'capture', 'review'],
  convert: ['offer', 'quote', 'terms', 'fit', 'stock', 'budget', 'listen', 'review'],
  basket: ['basket', 'capture', 'review'],
  return: ['booking', 'quote', 'review'],
  stock: ['stock', 'review'],
  cash: ['review'],
  team: ['review'],
  full: ['review'],
};
const causesByJob: Partial<Record<keyof typeof causes, (keyof typeof methods)[]>> = {
  price: ['terms', 'offer', 'budget', 'listen'],
  stock: ['stock', 'listen'],
  trust: ['listen', 'quote'],
  traffic: ['display', 'source', 'intro'],
  follow: ['booking', 'quote'],
  mix: ['basket'],
  capacity: ['review'],
  cash: ['review'],
};
export const hints = [
  'دغدغه و نشانه موفقیت را به زبان مالک روشن کن.',
  'دغدغه، مانع، شاخص و اقدام همسو نیستند. اولویت را دوباره از مالک بپرس.',
  'مثال و شاهدی برای علت نداریم. یک نمونه واقعی یا اقدام مشاهده‌ای انتخاب کن.',
  'یک علت رقیب را بررسی و دلیل رد یا پذیرش آن را ثبت کن.',
  'آمادگی یا منابع اجرای این کار کافی نیست. مانع را برطرف کن.',
  'محصول، مسئول و روش ثبت نتیجه را روشن کن.',
  'موعد مرور و شرط تغییر روش را دقیق بنویس.',
  'روش ناموفق را بدون تغییر تکرار نکن.',
  'چرخه خرید، نوع کسب‌وکار یا کانال فروش را مشخص کن.',
  'اثر نقدینگی، هزینه یا ظرفیت را قبل از فروش بیشتر بررسی کن.',
  'شعبه یا مبنای مقایسه را بررسی کن. برای سنجش شعبه کار متکی به فاکتور یا صندوق همان شعبه انتخاب کن.',
  'جمع‌بندی را برای مالک بخوان و توافق تازه بگیر.',
  'درآمد، مراجعه یا ظرفیت با برداشت جلسه سازگار نیست. مبنا را بازبینی کن.',
  'قبل از جلسه بعدی، نتیجه یا مانع اجرای توافق قبلی را ثبت کن.',
  'برای انتخاب این اقدام اول شاهد یا علت دیگری را بررسی کن.',
];
export const feedback = (flags: number) => hints.filter((_, i) => flags & (1 << i));
export function allowedActions(priority: keyof typeof priorities, cause: keyof typeof causes, model: string) {
  const byCause = causesByJob[cause];
  const list = choices[priority] ?? choices.unknown;
  return list.filter(
    (k) =>
      k === 'review' ||
      ((!byCause || byCause.includes(k)) &&
        (k !== 'terms' || model === 'credit') &&
        (k !== 'booking' || !['once', 'project'].includes(model))),
  );
}
export function quality(a: Answers) {
  let flags = 0;
  const mark = (i: number, b: unknown) => {
    if (b) flags |= 1 << i;
  };
  const meaningful = (v: string) =>
    !!v && v.trim().length >= 4 && !/^(بررسی|بیشتر|نامشخص|نمیدانم|تست|ندارد|[-.۰-۹0-9 ]+)$/.test(v.trim());
  const observed = a.proof !== 'guess' && meaningful(a.example) && meaningful(a.reason);
  const alternate =
    a.cause !== 'unknown' &&
    a.alternative !== 'unknown' &&
    a.alternative !== a.cause &&
    meaningful(a.distinction);
  const diagnostic = ['capture', 'listen', 'review', 'source'].includes(a.action);
  const bad = a.action !== 'none' && failedBefore(a, a.action);
  const options = allowedActions(a.priority, a.cause, a.model);
  mark(0, !meaningful(a.concern) || !meaningful(a.outcome) || a.concern === a.outcome);
  mark(
    1,
    (a.priority !== 'unknown' && a.reported !== 'unknown' && a.priority !== a.reported) ||
      a.aim !== a.priority ||
      !options.includes(a.action),
  );
  mark(2, !observed);
  mark(3, !alternate);
  mark(
    4,
    a.readiness !== 'ready' ||
      ['unknown', 'blocked'].includes(a.resources) ||
      ((a.stockLimit || a.restriction) && a.action !== 'review') ||
      (a.resources === 'limited' &&
        !['review', 'capture', 'listen', 'source', 'booking', 'quote'].includes(a.action)),
  );
  mark(5, !a.source || !a.responsible || !a.product);
  mark(6, !a.explicitReview || !meaningful(a.test));
  mark(7, bad && !meaningful(a.changed));
  mark(8, a.model === 'unknown' || a.channel === 'unknown');
  mark(
    9,
    (['full', 'cash', 'stock'].includes(a.economy) && !diagnostic) ||
      (['cash', 'full'].includes(a.priority) && !meaningful(a.moneyNote)),
  );
  mark(
    10,
    a.branchScope &&
      (!a.comparison ||
        ![
          'capture',
          'basket',
          'source',
          'intro',
          'stock',
          'offer',
          'terms',
          'budget',
          'fit',
          'review',
        ].includes(a.action)),
  );
  mark(11, !a.confirmed);
  mark(12, a.conflict);
  mark(13, a.reviewRequired && !meaningful(a.learning));
  mark(
    14,
    (!diagnostic && (a.channel === 'unknown' || a.model === 'unknown')) ||
      (!diagnostic && a.cause !== 'unknown' && (!observed || !alternate)) ||
      (!diagnostic && a.cause === 'unknown' && a.depth !== 'quick' && !observed) ||
      (a.alternative !== 'unknown' && a.alternative === a.cause),
  );
  const critical = [1, 4, 7, 9, 10, 12, 13, 14].some((i) => flags & (1 << i));
  const incomplete =
    [0, 5, 6].some((i) => flags & (1 << i)) ||
    a.action === 'none' ||
    (a.priority === 'unknown' && !diagnostic);
  const phase: Phase =
    !a.concern && !a.outcome
      ? 'draft'
      : critical && a.action !== 'none'
        ? 'check'
        : incomplete
          ? 'incomplete'
          : !a.confirmed
            ? 'ready'
            : 'completed';
  const points = [
    !(flags & 1) ? 15 : 0,
    !(flags & 256) ? 10 : 0,
    observed ? 15 : 0,
    observed && alternate && a.cause !== 'unknown' ? 15 : 0,
    !(flags & 2) && !a.conflict ? 15 : 0,
    !(flags & 16) && !(flags & 512) && a.resources !== 'unknown' ? 10 : 0,
    !(flags & 32) && a.aim === a.priority && meaningful(a.outcome) ? 10 : 0,
    phase === 'completed' ? 5 : 0,
    !(flags & 64) ? 5 : 0,
  ];
  const score =
    phase === 'draft'
      ? 0
      : Math.min(
          points.reduce((sum, n) => sum + n, 0),
          critical ? 49 : phase === 'completed' ? 100 : 79,
        );
  return { phase, flags, score, options };
}
export function signature(form: FormData) {
  return JSON.stringify(
    [...form.entries()]
      .filter(
        ([key]) =>
          !key.startsWith('$') && !['auto', 'confirmed', 'seal', 'version', 'intent', 'start'].includes(key),
      )
      .map(([k, v]) => [k, String(v).replace(/\r\n/g, '\n')])
      .sort(([x], [y]) => x.localeCompare(y, 'en')),
  );
}
export async function auditSession(db: PoolClient, a: Answers, phase: Phase, id?: string) {
  const { score, flags } = quality(a);
  await db.query('insert into public.discovery_checks(meeting_id,phase,score,flags) values($1,$2,$3,$4)', [
    id ?? null,
    phase,
    score,
    flags,
  ]);
}
export type Draft = { id: string; answers: Answers; fields: Record<string, string> };
export async function draft(db: PoolClient, base: string) {
  return (
    await db.query<Draft>(
      "select id,answers->'parsed' answers,answers->'fields' fields from public.discovery_drafts where seller_id=app.current_seller_id() and author=app.current_user_id() and base is not distinct from $1::uuid",
      [base || null],
    )
  ).rows[0];
}
