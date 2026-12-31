import { rank } from './economic.ts';
import { catalog, topics, detect, type Key } from './topics.ts';
export { topics, infer } from './topics.ts';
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
  kind?: 'intro';
  signal?: string;
  probe?: string;
  pattern?: Record<string, string>;
  collect?: string;
  actionDay?: string;
  topic: keyof typeof topics;
  related?: Key[];
  manual?: boolean;
  impact: keyof typeof impact;
  stage: keyof typeof stages;
  due: string;
  severity: number;
  urgency: number;
  effort?: number; expense?: number; delay?: number;
  confidence: number;
};
export type Entry = {
  checked?: boolean | null;
  confirmed?: boolean | null;
  id: string;
  origin: 'owner' | 'support';
  mine: boolean;
  shared: boolean;
  revision: number;
  body: Finding;
  saved: string;
};
export const historyFields = {
  تکرار: ['روزانه', 'هفتگی', 'ماهانه', 'فصلی', 'یک بار با پیامد جدی', 'نامشخص'],
  سابقه: ['کمتر از یک ماه', '۱ تا ۳ ماه', '۳ تا ۶ ماه', 'بیش از ۶ ماه'],
  'منبع شواهد': ['تجربه مالک', 'مشاهده مربی', 'گزارش فروشگاه', 'داده کیمیا'],
  'اقدام قبلی': ['انجام نشده', 'موفق', 'ناموفق', 'نتیجه نامعلوم'],
};
export function readFinding(f: FormData): Finding {
  const get = (k: string) => String(f.get(k) ?? '').trim();
  if (get('kind') === 'intro') {
    const detail = get('detail');
    if (!detail || detail.length > 8000 || detail.includes('\0'))
      throw Error('متن معرفی را تا ۸۰۰۰ نویسه وارد کنید.');
    return {
      kind: 'intro',
      title: 'معرفی اولیه کسب‌وکار',
      detail,
      topic: 'other',
      impact: 'other',
      stage: 'open',
      severity: 1,
      urgency: 1,
      confidence: 1,
      due: '',
      action: '',
      person: '',
      metric: '',
      reason: '',
      result: '',
      example: '',
      outcome: '',
    };
  }
  if (get('collect').length > 1000) throw Error('برنامه ثبت داده را کوتاه‌تر بنویسید.');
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
  const actionDay = get('actionDay');
  if (
    actionDay &&
    (!/^\d{4}-\d\d-\d\d$/.test(actionDay) ||
      !Number.isFinite(Date.parse(actionDay)) ||
      new Date(actionDay).toISOString().slice(0, 10) !== actionDay ||
      !text.action ||
      (due && actionDay > due))
  )
    throw Error('اقدام را بنویسید و روز اجرا را تا تاریخ مرور انتخاب کنید.');
  if (stage === 'doing' && !(text.action && text.person && text.metric && due))
    throw Error('برای اجرا، اقدام، مسئول، معیار و تاریخ مرور را تکمیل کنید.');
  if (stage === 'closed' && !text.result) throw Error('نتیجه بازبینی را ثبت کنید.');
  const topic = choice('topic', topics);
  const related = [...new Set(f.getAll('related').map(String))].filter((k) => k !== topic);
  if (related.some((k) => !Object.hasOwn(catalog, k))) throw Error('موضوع مرتبط معتبر نیست.');
  return {
    ...text,
    pattern: Object.fromEntries(
      Object.entries(historyFields).flatMap(([k, opts]) => (opts.includes(get(k)) ? [[k, get(k)]] : [])),
    ),
    ...(actionDay ? { actionDay } : {}),
    ...(get('collect') ? { collect: get('collect') } : {}),
    manual: f.get('mode') === 'manual' || topic !== 'other',
    related: related as Key[],
    topic,
    impact: choice('impact', impact),
    stage,
    due,
    severity: Number(choice('severity', levels)),
    urgency: Number(choice('urgency', levels)),
    ...Object.fromEntries(['effort','expense','delay'].filter(k=>get(k)).map(k=>[k,Number(choice(k,levels))])),
    confidence: Number(choice('confidence', levels)),
  };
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
export function classify(b: Finding): Finding['topic'] {
  if (b.topic !== 'other' && Object.hasOwn(catalog, b.topic)) return b.topic;
  if (b.manual) return 'other';
  const suggestions = detect(b.title, b.detail, b.example, b.reason);
  return suggestions.length === 1 ? suggestions[0].key : 'other';
}
type GoalGap = { revenueLeft: number | null; profitLeft: number | null };
const aligned = (b: Finding, goal?: GoalGap | null) =>
  !!goal &&
  (((b.impact === 'both' || b.impact === 'revenue') && (goal.revenueLeft ?? 0) > 0) ||
    ((b.impact === 'both' || b.impact === 'profit') && (goal.profitLeft ?? 0) > 0));

export function rankedFindings(rows: Entry[], today: string, goal?: GoalGap | null) {
  const active = rows.filter((x) => x.body.kind !== 'intro' && x.body.stage !== 'closed');
  const score = (b: Finding) => rank(b,today,aligned(b,goal));
  return active.sort((a, b) => score(b.body) - score(a.body));
}
export function priority(rows: Entry[], today: string, signal = 'unknown', goal?: GoalGap | null) {
  const active = rankedFindings(rows, today, goal);
  const due = (b: Finding) => !!b.due && b.due <= today;
  const first = active[0];
  if (!first) return null;
  const b = first.body;
  const topic = classify(b);
  const ambiguity =
    topic === 'other' && !b.manual && detect(b.title, b.detail, b.example, b.reason).length > 1;
  const prompt =
    topic === 'other'
      ? ambiguity
        ? 'چند موضوع در متن دیده شد. در ویرایش نوشته، مسئله اصلی را مشخص کنید.'
        : 'یک نمونه واقعی و یک نشانه قابل اندازه‌گیری ثبت کنید.'
      : catalog[topic].probe;
  const mismatch =
    signal !== 'unknown' && topic !== 'other' && topic !== signal && !b.related?.some((k) => k === signal);
  const counterpart =
    topic !== 'other' && active.some((x) => x.origin !== first.origin && classify(x.body) === topic);
  const verify = ambiguity || mismatch || b.confidence === 1 || !b.example;
  const next = due(b)
    ? 'موعد مرور رسیده است. نتیجه را با معیار «' + (b.metric || b.outcome || b.title) + '» مقایسه کنید.'
    : b.stage === 'doing'
      ? 'پیگیری اجرا · ' + b.action
      : verify
        ? 'ابتدا فرضیه را بررسی کنید. ' + prompt
        : b.action || prompt;
  return {
    first,
    next,
    topic,
    mismatch,
    matched: !!counterpart,
    signal,
    goal: aligned(b, goal) ? goal : null,
  };
}
