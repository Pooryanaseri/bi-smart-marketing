import { toLatinDigits } from './digits.mjs';
import { sectors } from './coaching.mjs';
import {
  type Limits,
  type Channel,
  type TargetPlan,
  type Work,
  planDay,
  work,
  dayBrief,
} from './growth-target.ts';
import type { Journal, Profile } from '../modules/coaching';
import { toman } from './explain.mjs';

export type Turns = { role: string; text: string }[];
const fa = (n: number) => n.toLocaleString('fa-IR');
export function parseLimits(message: string) {
  const text = toLatinDigits(message)
    .replace(/ي/g, 'ی')
    .replace(/ك/g, 'ک')
    .replace(/[‌\s]+/g, ' ')
    .replace(/(\d)[٬,](?=\d{3}(?:\D|$))/g, '$1')
    .trim();
  const value: Limits = {};
  let question = '';
  if (/\d[,٬٫.]\d/.test(text)) return { value, question: 'عدد را بدون اعشار و با واحد کامل می‌گویی؟' };
  const times = [...text.matchAll(/(\d+|نیم|یک|دو|سه|پنج|ده) *(دقیقه|ساعت)/g)];
  if (times.length) {
    const [, n, unit] = times[0];
    const words: Record<string, number> = { نیم: 0.5, یک: 1, دو: 2, سه: 3, پنج: 5, ده: 10 };
    const minutes = (words[n] ?? Number(n)) * (unit === 'ساعت' ? 60 : 1);
    if (
      times.length !== 1 ||
      /(?:دقیقه|ساعت) (?:هم )?(?:وقت |فرصت )?ندار/.test(text) ||
      /[آ-ی]/.test(text.charAt((times[0].index ?? 0) - 1)) ||
      /(?:دو|سه|پنج|ده|بیست|سی|چهل|پنجاه|شصت) و (?:یک|دو|سه|پنج|ده)/.test(text) ||
      !Number.isInteger(minutes) ||
      minutes > 1440 ||
      /[-٫.\/] *\d|\d+ *(?:تا|یا) *\d|ساعت و (?:نیم|ربع|\d)|هر (تماس|پیشنهاد|ارتباط)|دقیقه برای هر/.test(text)
    )
      question = 'برای مجموع کارهای امروز دقیقاً چند دقیقه وقت داری؟';
    else value.minutes = minutes;
  }
  if (!times.length && /(?:چهار|شش|هفت|هشت|نه|بیست|سی|چهل|پنجاه|شصت|ربع) *(دقیقه|ساعت)/.test(text))
    question = 'زمان امروز را با عدد و واحد دقیقه می‌گویی؟';
  if (/هیچ (وقت|زمان|فرصتی?) ندار|اصلا[ً]? وقت ندار/.test(text) && value.minutes == null) value.minutes = 0;
  if (
    /(?:امکان|اجازه|فرصت|وقت) (?:تماس|ارتباط)(?: گرفتن)? (?:رو |را )?ندار|(?:نمی توان|نمیتوان|نمی تون|نمیتون)[^،.]{0,40}?(?<!ولی )(?<!اما )(?:تماس بگیر|زنگ بزن)|زنگ نزن|تماس (?:ممنوع|نگیر|نمی گیر|نمی تون|ندار|ممکن نیست|نمیشه|نشه|نزن)|بدون تماس/.test(
      text,
    )
  )
    value.contacts = true;
  if (/موجودی ندار|کالای? مکمل ندار|بدون (?:فروش|پیشنهاد) مکمل|مکمل (?:ندار|ممنوع|نمی فرو)/.test(text))
    value.addons = true;
  if (/بودجه ندار|پول ندار|بدون هزینه|بدون بودجه|بودجه (?:امروز )?صفر/.test(text)) value.budget = 0;
  const money = [...text.matchAll(/(\d+) *(هزار|میلیون)? *(تومان|تومن|ریال)/g)];
  if (/بودجه|سقف هزینه|پول دار|برای هزینه/.test(text)) {
    if (
      money.length === 1 &&
      value.budget == null &&
      !/[-٫.\/] *\d|\d+ *(?:تا|یا) *\d|\d+ *(?:میلیون|هزار) و (?:\d|[آ-ی]+ هزار)/.test(text)
    ) {
      const [, n, scale, unit] = money[0];
      const budget = Math.floor(
        (Number(n) * (scale === 'هزار' ? 1000 : scale === 'میلیون' ? 1000000 : 1)) / (unit === 'ریال' ? 10 : 1),
      );
      if (Number.isSafeInteger(budget) && budget <= 1e13) value.budget = budget;
    }
    if ((value.budget == null && /\d/.test(text)) || (value.budget === 0 && money.some((m) => Number(m[1]) > 9)))
      question = 'سقف هزینه مستقیم امروز را با یک عدد و واحد تومان یا ریال می‌گویی؟';
  }
  if (/فردا|دیروز|هفته بعد/.test(text) && Object.keys(value).length) question = 'برای خود امروز چه محدودیتی داری؟';
  return { value, question };
}
export function combine(a: Limits, b: Limits): Limits {
  const v: Limits = {};
  if (a.contacts || b.contacts) v.contacts = true;
  if (a.addons || b.addons) v.addons = true;
  for (const k of ['minutes', 'budget'] as const)
    if (a[k] != null || b[k] != null) v[k] = Math.min(a[k] ?? Infinity, b[k] ?? Infinity);
  return v;
}
export function constraints(p: Profile, date: string) {
  return combine(
    p.noteLimits && (!p.noteLimits.date || p.noteLimits.date === date) ? p.noteLimits.value : {},
    p.todayLimits?.date === date ? p.todayLimits.value : {},
  );
}
export function describe(v: Limits) {
  return [
    v.minutes != null ? fa(v.minutes) + ' دقیقه' : '',
    v.budget != null ? 'بودجه ' + fa(v.budget) + ' تومان' : '',
    v.contacts ? 'بدون تماس' : '',
    v.addons ? 'بدون فروش مکمل' : '',
  ]
    .filter(Boolean)
    .join('، ');
}
export function personalPrompt(p: Profile, focus: string, solo = false) {
  const sector = (sectors[p.sector ?? 'general'] ?? sectors.general)[1];
  const novice = (p.skills?.[focus] ?? 0) <= 1;
  const who =
    !solo && (p.team ?? 1) > 1 ? 'کدام همکار نتیجه را ثبت می‌کند؟' : 'خودت چه زمانی نتیجه را ثبت می‌کنی؟';
  return (
    (p.vision ? 'هدف تو «' + p.vision + '». ' : '') +
    sector +
    ' ' +
    (novice
      ? 'برای شروع، دلیل پذیرش یا رد اولین پیشنهاد را بنویس. ' + who
      : 'کدام عدد باعث می‌شود فردا روش را عوض کنی؟')
  );
}
export function scenario(message: string, history: Turns, today: string) {
  const parsed = parseLimits(message);
  const last = history.at(-1);
  const marker = 'بررسی ' + today + ' · ';
  const coach = (text: string) => text.startsWith('مربی رشد · ');
  const series = history
    .slice(-6)
    .reverse()
    .filter((t) => t.role === 'assistant');
  const stop = series.findIndex(
    (t) => !coach(t.text) || (t.text.includes('بررسی 20') && !t.text.includes(marker)),
  );
  const recent = series.slice(0, stop < 0 ? series.length : stop).find((t) => t.text.includes(marker));
  const follow = last?.role === 'assistant' && !!recent;
  const previous = follow && recent ? parseLimits(recent.text.split(marker)[1].split('.')[0]).value : {};
  const reset = /از نو|محدودیت قبلی را حذف/.test(message);
  const value = reset ? parsed.value : { ...previous, ...parsed.value };
  return {
    ...parsed,
    value,
    requested:
      Object.keys(parsed.value).length > 0 ||
      !!parsed.question ||
      !!(follow && /راه دیگر|ادامه|برنامه جبران|ساده‌تر|بودجه|چرا همین/.test(message)),
  };
}
export type Dialogue = { day?: TargetPlan | null; options?: Channel[]; blocked?: Work[] };
export function preview(message: string, j: Journal, g: Dialogue, today: string, history: Turns) {
  const { requested, value, question } = scenario(message, history, today);
  if (!requested) return '';
  if (question) return question;
  const d = g.day;
  const head = 'بررسی ' + today + ' · ' + describe(value) + '.\n';
  if (!d) return head + 'اول هدف درآمد یا سود فروشگاه را تعیین کن. برای امروز چه عددی را می‌خواهی بسنجی؟';
  if (d.pace.date !== today)
    return head + 'تاریخ تحلیل با امروز یکسان نیست. برای برنامه امروز، ابتدا داده‌ها را به‌روز کن.';
  if (d.guard) return head + d.guard;
  const limits = {
    ...d.limits,
    minutes: Math.min(d.limits.minutes, value.minutes ?? Infinity),
    budget: Math.min(d.limits.budget, value.budget ?? Infinity),
    unavailable: [
      ...new Set([...(d.limits.unavailable ?? []), ...(['contacts', 'addons'] as Work[]).filter((k) => value[k])]),
    ],
  };
  const next = planDay(d.pace, g.options ?? [], limits, '', d.focus, g.blocked);
  const first = next.lines[0],
    second = next.lines[1];
  const info =
    'سقف کل روز با احتساب ثبت‌های قبلی · ' + fa(limits.minutes) + ' دقیقه و ' + toman(limits.budget) + '. ';
  const warning = j.active
    ? 'تعهد باز داری. این مقایسه جایگزین تعهد فعلی نشده است. '
    : 'برای اعمال، محدودیت امروز را در مسیر رشد تأیید کن. ';
  if (limits.minutes === 0)
    return head + 'برای امروز کاری اضافه نمی‌کنیم. چه زمانی برای بازبینی بعدی مناسب است؟ ' + warning;
  return (
    head +
    info +
    dayBrief(next) +
    (second
      ? ' سپس ' + fa(second.count) + ' ' + work[second.key].unit + ' در ' + fa(second.minutes) + ' دقیقه. '
      : ' ') +
    (!first && next.notes.length ? next.notes.join(' ') + ' ' : '') +
    warning +
    (first
      ? personalPrompt(j.profile, next.focus, /تنها هستم|نیرو ندار/.test(message))
      : 'کدام محدودیت را می‌توانی تغییر دهی؟')
  );
}

export function draftLink(value: Limits, today: string, revision: number) {
  const params = new URLSearchParams({ day: today, rev: String(revision) });
  for (const [key, n] of Object.entries(value)) if (n !== undefined && n !== false) params.set(key, String(n));
  return '/growth#today-limits?' + params;
}
