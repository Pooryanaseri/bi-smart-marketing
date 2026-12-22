import { budgetOf } from './growth-money.ts';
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
// A deadline is a clock reading, never a duration. Resolve only explicit
// times in the store's calendar, and ask before interpreting ambiguous AM/PM.
export function parseLimits(message: string, now = new Date()) {
  let text = toLatinDigits(message)
    .replace(/ي/g, 'ی')
    .replace(/ك/g, 'ک')
    .replace(/[‌\s]+/g, ' ')
    .replace(/(\d)[٬,](?=\d{3}(?:\D|$))/g, '$1')
    .trim();
  const value: Limits = {};
  let question = '';
  const onlySms =
    /(?:فقط|صرفا[ً]?|تنها) (?:از طریق |با |اجازه |امکان )?(?:ارسال )?(?:پیامک|اس ام اس|sms)|(?:پیامک|اس ام اس|sms) (?:تنها راه|فقط مجاز)/i.test(
      text,
    );
  if (/(?:پیامک|sms) (?:فقط برای|فقط به|به جز|به شرط)|فقط (?:برای|به) .{1,40}پیامک/i.test(text))
    return {
      value: {},
      question: 'مخاطب پیامک محدود است. ابتدا گروه مجاز را بررسی کن. تا آن زمان «بدون پیامک» را انتخاب کن.',
    };
  const noSms =
    /(?:بدون |ممنوعیت )(?:ارسال )?پیامک|پیامک (?:ارسال )?(?:نفرست|ممنوع|نده|نمی|ندار)|نمی ?(?:خوام|خواهم|توانم|تونم)(?:(?!فقط|صرفا|تنها|ولی|اما|زنگ|تماس)[^،.]){0,24}پیامک/.test(
      text,
    );
  if (onlySms && noSms) return { value: {}, question: 'ارسال پیامک مجاز است یا هیچ پیامی نفرستیم؟' };
  if (onlySms) value.smsOnly = true;
  if (
    /(?:تماس|زنگ|تلفن)[^،.]{0,28}(?:نداشته باش|دوست ندارم|نمی ?خواهم|امکان ندارد|معذورم|مقدور نیست|مجاز نیست|اجازه ندارم)|(?:بی خیال|بیخیال) (?:زنگ|تماس)|تماس تلفنی (?:نه|نکن)|نمی ?خوام[^،.]{0,32}تلفنی/.test(
      text,
    )
  )
    value.contacts = true;
  if (noSms) value.noSms = true;
  if (
    /(?:نمی ?(?:خوام|خواهم|شه|شود|تونم|توانم|گیرم)|نباید|اجازه ندارم|مایل نیستم|قصد ندارم)[^،.]{0,55}(?:زنگ|تماس|تلفن)|(?:زنگ|تماس|تلفن)[^،.]{0,32}(?:نمی ?(?:زن|گیر|خوام|خواهم|شه|شود|تونم|توانم)|مجاز نیست|ممنوع|نزن|نگیر|نکن)|بدون (?:زنگ|تماس)/.test(
      text,
    )
  )
    value.contacts = true;
  if (/فقط (?:پیام|واتساپ|تلگرام)(?!ک)/.test(text))
    return {
      value: {},
      question:
        'کدام روش مجاز است؟ اگر فقط پیامک مجاز است، زمان و بودجه امروز را با عبارت «فقط پیامک» بنویس.',
    };
  if (/تا ساعت|تا [0-9]{1,2}(?::| (?:صبح|عصر|شب|بعد از ظهر))/.test(text)) {
    const match = text.match(
      /تا (?:ساعت )?(\d{1,2})(?::(\d{2}))?(?: *(صبح|عصر|شب|ظهر|بعد از ظهر|بعدازظهر))?(?= |$|[،.؟])/,
    );
    const clarify = () => ({
      value: {} as Limits,
      question:
        'تا چه ساعتی به وقت تهران فرصت داری؟ ساعت را مثل ۱۵:۳۰ یا زمان آزاد را به دقیقه با محدودیت‌های امروز بنویس.',
    });
    if (
      !match ||
      /فردا|دیروز|از ساعت|یا ساعت|تا ساعت.*تا ساعت|ساعت و| و نیم| و ربع|دقیقه|ربع|نیم ساعت|تا ساعت .* یا /.test(
        text,
      )
    )
      return clarify();
    let h = Number(match[1]);
    const m = Number(match[2] ?? 0),
      period = match[3];
    if (
      h > 23 ||
      m > 59 ||
      (!period && h >= 1 && h <= 12 && !match[2] && !match[1].startsWith('0')) ||
      (period && (!h || h > 12 || (h === 12 && period === 'صبح')))
    )
      return clarify();
    if (period && period !== 'صبح') h = (h % 12) + (period === 'شب' && h === 12 ? 0 : 12);
    if (period === 'شب' && h === 0) return clarify();
    const clock = new Intl.DateTimeFormat('en-GB', {
      timeZone: 'Asia/Tehran',
      hourCycle: 'h23',
      hour: '2-digit',
      minute: '2-digit',
      second: '2-digit',
    })
      .format(now)
      .split(':')
      .map(Number);
    const minutes = Math.floor(h * 60 + m - clock[0] * 60 - clock[1] - clock[2] / 60);
    if (minutes < 0)
      return { value: {}, question: 'این ساعت امروز در تهران گذشته است. الان چند دقیقه وقت داری؟' };
    text = text.replace(match[0], String(minutes) + ' دقیقه');
  }
  text = text
    .replace(/(?:یک|یه|1) ساعت و (?:یک )?ربع/g, '75 دقیقه')
    .replace(/(?:یک|یه|1) ساعت و نیم/g, '90 دقیقه')
    .replace(/(?:سه|3) ربع(?: ساعت)?/g, '45 دقیقه')
    .replace(
      /(^| )(چهار|شش|هفت|هشت|نه|بیست|سی|چهل|پنجاه|شصت) (دقیقه|ساعت)/g,
      (_, space, n: string, u) =>
        space +
        (
          { چهار: 4, شش: 6, هفت: 7, هشت: 8, نه: 9, بیست: 20, سی: 30, چهل: 40, پنجاه: 50, شصت: 60 } as Record<
            string,
            number
          >
        )[n] +
        ' ' +
        u,
    );
  if (/\d[,٬٫.]\d/.test(text)) return { value: {}, question: 'عدد را بدون اعشار و با واحد کامل می‌گویی؟' };
  // Do not commit a partial restriction the planner cannot enforce.
  if (
    /(?:تماس|زنگ|ارتباط)[^،.]{0,32}فقط|فقط (?:می تونم |می توانم )?(?:با|به) [^،.]{1,40}(?:تماس|زنگ)|(?:تماس|ارتباط) (?:به جز|به شرط)/.test(
      text.replace(/فقط (?:با |از طریق )?(?:ارسال )?(?:پیامک|اس ام اس|sms)/gi, ''),
    )
  )
    return {
      value: {},
      question: /دقیقه|ربع|ساعت|بودجه|تومان/.test(text)
        ? 'محدودیت تماس همراه با زمان یا بودجه را دوباره در یک جمله با عبارت «بدون تماس» و مقادیر امروز بنویس تا چیزی از قلم نیفتد.'
        : 'اجازه تماس مشروط است. تا وقتی گروه مجاز را جداگانه بررسی نکرده‌ای، برنامه امروز را بدون تماس بچینیم؟ برای تأیید بنویس «بدون تماس».',
    };
  const zero = /(?:اصلا[ً]? |هیچ |دیگه |دیگر |الان |حال[ااً] )(?:(?:وقت|زمان|فرصت)ی? )ندار/.test(text);
  const quarter = /(?:^| )(?:یک |یه |1 )?ربع(?: ساعت)?(?= |$|[،.])/.test(text);
  if (
    quarter &&
    /(?:دو|سه|چهار|[2-9]|و|هر) ربع|ساعت و|ربع (?:برای هر|هم )?(?:وقت )?ندار|[0-9] ساعت|نیم ساعت/.test(text)
  )
    return { value: {}, question: 'مجموع زمان آزاد امروز چند دقیقه است؟' };
  const times = [...text.matchAll(/(\d+|نیم|یک|دو|سه|پنج|ده) *(دقیقه|ساعت)/g)];
  if (quarter && !times.length) value.minutes = 15;
  if (times.length) {
    const [, n, unit] = times[0];
    const words: Record<string, number> = { نیم: 0.5, یک: 1, دو: 2, سه: 3, پنج: 5, ده: 10 };
    const minutes = (words[n] ?? Number(n)) * (unit === 'ساعت' ? 60 : 1);
    if (
      quarter ||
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
  if (
    !quarter &&
    !times.length &&
    /(?:چهار|شش|هفت|هشت|نه|بیست|سی|چهل|پنجاه|شصت|ربع) *(دقیقه|ساعت)/.test(text)
  )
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
  if (zero && (times.length || quarter))
    question = 'زمان قبلی و فعلی متفاوت است. الان چند دقیقه فرصت داری؟ اگر وقت نداری عدد ۰ دقیقه را بنویس.';
  else if (zero) value.minutes = 0;
  if (
    /تماس(?: تلفنی)? (?:را |رو )?(?:نمی ?تونم|نمی ?توانم|نمی ?شه|نمیشه|مقدور نیست|نمی ?گیرم|ندارم)|نمی ?(?:توانم|تونم) تماس تلفنی بگیرم/.test(
      text,
    )
  )
    value.contacts = true;
  const money = budgetOf(text);
  if (money.question) question = money.question;
  else if (money.budget != null) value.budget = money.budget;
  if (/فردا|دیروز|هفته بعد/.test(text) && Object.keys(value).length)
    question = 'برای خود امروز چه محدودیتی داری؟';
  return { value: question ? ({} as Limits) : value, question };
}
export function combine(a: Limits, b: Limits): Limits {
  const v: Limits = {};
  if (a.smsOnly || b.smsOnly) v.smsOnly = true;
  if (a.noSms || b.noSms) v.noSms = true;
  if (a.contacts || b.contacts) v.contacts = true;
  if (a.addons || b.addons) v.addons = true;
  for (const k of ['minutes', 'budget'] as const)
    if (a[k] != null || b[k] != null) v[k] = Math.min(a[k] ?? Infinity, b[k] ?? Infinity);
  return v;
}
export function constraints(p: Profile, date: string) {
  return combine(
    p.noteLimits && (!p.noteLimits.date || p.noteLimits.date === date)
      ? p.constraint && parseLimits(p.constraint).question
        ? { budget: 0 }
        : p.noteLimits.value
      : {},
    p.todayLimits?.date === date ? p.todayLimits.value : {},
  );
}
export function describe(v: Limits) {
  return [
    v.minutes != null ? fa(v.minutes) + ' دقیقه' : '',
    v.budget != null ? 'بودجه ' + fa(v.budget) + ' تومان' : '',
    v.smsOnly ? 'فقط پیامک' : '',
    v.noSms ? 'بدون پیامک' : '',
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
export function scenario(message: string, history: Turns, today: string, now = new Date()) {
  const last = history.at(-1);
  const answering =
    last?.role === 'assistant' && last.text.startsWith('مربی رشد · ') && last.text.includes('ساعت را مثل');
  const clock = toLatinDigits(message).trim();
  const prior = history.at(-2);
  let input = message;
  if (answering && /^(?:ساعت )?\d{1,2}(?::\d\d)?(?: *(?:صبح|ظهر|عصر|شب|بعد از ظهر|بعدازظهر))?$/.test(clock)) {
    const resolved = 'تا ساعت ' + clock.replace(/^ساعت /, '');
    input =
      prior?.role === 'user' && /تا ساعت/.test(prior.text)
        ? toLatinDigits(prior.text).replace(
            /تا ساعت *(?:\d{1,2}(?::\d\d)?|[آ-ی]+)(?: *(?:صبح|ظهر|عصر|شب|بعد از ظهر|بعدازظهر))?/,
            resolved,
          )
        : resolved;
  }
  const parsed = parseLimits(input, now);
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
  if (
    /^(?:بله|آره|تأیید|تایید)[.!؟ ]*$/.test(message.trim()) &&
    last?.role === 'assistant' &&
    last.text.startsWith('مربی رشد · ') &&
    last.text.includes('اجازه تماس مشروط است')
  )
    parsed.value.contacts = true;
  const reset = /از نو|محدودیت قبلی را حذف/.test(message);
  const value = parsed.question ? {} : reset ? parsed.value : { ...previous, ...parsed.value };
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
  if (value.smsOnly || d.limits.smsOnly) {
    if (value.noSms || d.limits.noSms || value.minutes === 0 || d.limits.minutes === 0)
      return head + 'با این محدودیت‌ها اقدامی برای ارسال پیشنهاد نمی‌کنم.';
    return (
      head +
      'تماس تلفنی و فروش مکمل کنار گذاشته شدند. پس از تأیید محدودیت امروز، در مقایسه هفتگی فقط گزینه پیامک برای مخاطبان مجاز با توجه به زمان، بودجه و سود بررسی می‌شود. پیامی ارسال نشده است.'
    );
  }
  const limits = {
    ...d.limits,
    minutes: Math.min(d.limits.minutes, value.minutes ?? Infinity),
    budget: Math.min(d.limits.budget, value.budget ?? Infinity),
    unavailable: [
      ...new Set([
        ...(d.limits.unavailable ?? []),
        ...(['contacts', 'addons'] as Work[]).filter((k) => value[k]),
      ]),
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
  for (const [key, n] of Object.entries(value))
    if (n !== undefined && n !== false) params.set(key, String(n));
  return '/growth#today-limits?' + params;
}
