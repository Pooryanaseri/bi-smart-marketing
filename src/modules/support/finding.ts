export const topics = {
  other: 'مسئله اختصاصی',
  reach: 'جذب مشتری',
  convert: 'تبدیل به خرید',
  basket: 'مبلغ خرید',
  return: 'بازگشت مشتری',
  stock: 'موجودی',
  full: 'ظرفیت',
  cash: 'نقدینگی و سود',
  team: 'تیم و مدیریت',
};
export const levels = { 1: 'کم', 2: 'متوسط', 3: 'زیاد' };
export const impact = { revenue: 'درآمد', profit: 'سود', both: 'درآمد و سود', other: 'سایر اهداف' };
export const stages = { open: 'نیاز به بررسی', doing: 'در حال اجرا', closed: 'مرور شده' };
export const fields = {
  title: 'عنوان مسئله',
  detail: 'شرح مسئله',
  outcome: 'نتیجه مطلوب',
  example: 'شواهد و مشاهدات',
  reason: 'علت احتمالی',
  action: 'اقدام پیشنهادی',
  person: 'مسئول پیگیری',
  metric: 'معیار موفقیت',
  result: 'نتیجه بازبینی',
};
export type Finding = { [K in keyof typeof fields]: string } & {
  topic: keyof typeof topics;
  impact: keyof typeof impact;
  stage: keyof typeof stages;
  due: string;
  severity: number;
  urgency: number;
  confidence: number;
};
export type Entry = {
  id: string;
  origin: 'owner' | 'support';
  mine: boolean;
  shared: boolean;
  revision: number;
  body: Finding;
  saved: string;
};
export function readFinding(f: FormData): Finding {
  const get = (k: string) => String(f.get(k) ?? '').trim();
  const choice = <T extends object>(k: string, opts: T) => {
    const v = get(k);
    if (!Object.hasOwn(opts, v)) throw Error('گزینه‌های فرم را دوباره بررسی کنید.');
    return v as keyof T;
  };
  const text = Object.fromEntries(Object.keys(fields).map((k) => [k, get(k)])) as Pick<
    Finding,
    keyof typeof fields
  >;
  if (
    !text.title ||
    Object.entries(text).some(
      ([k, v]) => v.includes('\0') || v.length > (k === 'title' ? 160 : k === 'detail' ? 8000 : 1000),
    )
  )
    throw Error('عنوان مسئله الزامی است. طول نوشته‌ها را بررسی کنید.');
  const due = get('due'),
    stage = choice('stage', stages);
  if (
    due &&
    (!/^\d{4}-\d\d-\d\d$/.test(due) ||
      !Number.isFinite(Date.parse(due)) ||
      new Date(due).toISOString().slice(0, 10) !== due)
  )
    throw Error('تاریخ مرور معتبر نیست.');
  if (stage === 'doing' && !(text.action && text.person && text.metric && due))
    throw Error('برای اجرا، اقدام، مسئول، معیار و تاریخ مرور را تکمیل کنید.');
  if (stage === 'closed' && !text.result) throw Error('نتیجه بازبینی را ثبت کنید.');
  return {
    ...text,
    topic: choice('topic', topics),
    impact: choice('impact', impact),
    stage,
    due,
    severity: Number(choice('severity', levels)),
    urgency: Number(choice('urgency', levels)),
    confidence: Number(choice('confidence', levels)),
  };
}
export function infer(text: string): Finding['topic'] {
  const tests: Partial<Record<Finding['topic'], RegExp>> = {
    team: /نیروی انسانی|آموزش فروش|رفتار فروشنده|اختلاف شرکا|کارکنان/,
    cash: /نقدینگی|وصول|حاشیه سود/,
    stock: /کمبود موجودی|اتمام موجودی|کسری کالا/,
    convert: /نمی.?(خر|خرید)|نرخ تبدیل|بدون خرید/,
    basket: /سبد خرید|مبلغ خرید/,
    return: /خرید مجدد|تکرار خرید/,
    reach: /جذب مشتری|کمبود مشتری|مراجعه کم/,
    full: /کمبود ظرفیت|ظرفیت تکمیل/,
  };
  return (Object.keys(tests) as Finding['topic'][]).find((k) => tests[k]?.test(text)) ?? 'other';
}
export const template = Object.values(fields)
  .map((k) => k + '： ')
  .join('\n');
export function parseReport(raw: string) {
  const lines = raw.replace(/^\uFEFF/, '').split(/\r?\n/);
  const result: Partial<Record<keyof typeof fields, string>> = {};
  let key: keyof typeof fields = 'detail';
  for (const line of lines) {
    const name = (Object.keys(fields) as (keyof typeof fields)[]).find(
      (k) => line.trimStart().startsWith(fields[k] + '：') || line.trimStart().startsWith(fields[k] + ':'),
    );
    if (name) key = name;
    const value = name ? line.trimStart().slice(fields[name].length + 1) : line;
    result[key] = [result[key], value].filter(Boolean).join('\n').trim();
  }
  return result;
}
const prompts: Record<Finding['topic'], string> = {
  other: 'یک نمونه واقعی و یک نشانه قابل اندازه‌گیری ثبت کنید.',
  convert: 'مراجعه و خرید را در دو شیفت مشابه بشمارید.',
  reach: 'منبع آشنایی مراجعه‌کنندگان را ثبت کنید.',
  basket: 'میانگین مبلغ فاکتور را در دو دوره مشابه مقایسه کنید.',
  return: 'خرید مجدد مشتریان هم‌دوره را بسنجید.',
  team: 'یک رفتار مشخص تیم و پیامد آن را در دو شیفت ثبت کنید.',
  cash: 'فروش، سود و مبلغ وصول‌شده را جداگانه بررسی کنید.',
  stock: 'فروش‌های از دست رفته به علت نبود کالا را ثبت کنید.',
  full: 'زمان انتظار و تعداد سفارش‌های ردشده را بشمارید.',
};
export function priority(
  rows: Entry[],
  today: string,
  signal = 'unknown',
  goal?: { revenueLeft: number | null; profitLeft: number | null } | null,
) {
  const active = rows.filter((x) => x.body.stage !== 'closed');
  const due = (b: Finding) => !!b.due && b.due <= today;
  const aligned = (b: Finding) =>
    !!goal &&
    (((b.impact === 'both' || b.impact === 'revenue') && (goal.revenueLeft ?? 0) > 0) ||
      ((b.impact === 'both' || b.impact === 'profit') && (goal.profitLeft ?? 0) > 0));
  const score = (b: Finding) =>
    Number(b.severity) + Number(b.urgency) + (due(b) ? 7 : 0) + (aligned(b) ? 0.5 : 0);
  const first = active.sort((a, b) => score(b.body) - score(a.body))[0];
  if (!first) return null;
  const b = first.body;
  const topic = b.topic === 'other' ? infer(b.title + ' ' + b.detail) : b.topic;
  const mismatch = signal !== 'unknown' && topic !== 'other' && topic !== signal;
  const counterpart = active.find(
    (x) =>
      x.origin !== first.origin &&
      (x.body.topic === 'other' ? infer(x.body.title + ' ' + x.body.detail) : x.body.topic) === topic &&
      topic !== 'other',
  );
  const verify = mismatch || b.confidence === 1 || !b.example;
  const next = due(b)
    ? 'موعد مرور رسیده است. نتیجه را با معیار «' + (b.metric || b.outcome || b.title) + '» مقایسه کنید.'
    : b.stage === 'doing'
      ? 'پیگیری اجرا · ' + b.action
      : verify
        ? 'ابتدا فرضیه را بررسی کنید. ' + prompts[topic]
        : b.action || prompts[topic];
  return { first, next, topic, mismatch, matched: !!counterpart, signal, goal: aligned(b) ? goal : null };
}
