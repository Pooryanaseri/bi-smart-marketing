// «کیمیاگر» (was «دستیار پیشخوان»): short, colloquial Persian advice for an owner standing at the counter ("چی بفروشم؟", "به کی زنگ
// بزنم؟"). Pure (tested in tests/assistant.test.mjs): the tools' definitions, the system prompt, the rule-based intent
// router that answers without a language model (the default, and the fallback when the model is off, unreachable or
// declines), and the composer of those answers. Every number comes from a tool result; nothing here invents one.

import { toLatinDigits } from './digits.mjs';

const intFmt = new Intl.NumberFormat('fa-IR', { maximumFractionDigits: 0 });
const n = (v) => intFmt.format(Math.round(Number(v ?? 0)));
const toman = (v) => {
  const x = Number(v ?? 0);
  if (Math.abs(x) >= 1e6) return `${new Intl.NumberFormat('fa-IR', { maximumFractionDigits: 1 }).format(Math.round(x / 1e5) / 10)} میلیون`;
  if (Math.abs(x) >= 1e4) return `${n(x / 1e3)} هزار`;
  return n(x);
};

/** Tool names the model may call; each is read-only and runs under the caller's own tenant (RLS). */
export const TOOL_NAMES = ['customer_ranking', 'today_tasks', 'who_to_call', 'what_to_sell', 'what_to_order', 'customer_segments', 'sales_report', 'single_purchase', 'performance', 'app_guide', 'product_lookup', 'product_ranking', 'business_guidance', 'product_sales'];

/** Function definitions for OpenAI-compatible function calling (DeepSeek): none takes an argument. */
export const TOOLS = [
  { name: 'customer_ranking', description: 'مشتری‌های برتر از نظر مبلغ، سود ثبت‌شده یا تعداد فاکتور در دوره.' },
  { name: 'today_tasks', description: 'کارهای امروز: پیشنهادهای هوشمند منتظر تأیید یا آماده اجرا، با سود خالص مورد انتظار هرکدام. برای «امروز چکار کنم؟».' },
  { name: 'who_to_call', description: 'مشتری‌های همیشگی که از موعد خریدشان گذشته و رضایت پیام دارند، به ترتیب ارزش؛ با چند روز گذشته، فاصله معمول و دسته محبوب. برای «به کی زنگ بزنم؟».' },
  { name: 'what_to_sell', description: 'چه چیزی را امروز پیشنهاد بدهم: کالای مکمل پرسود سر صندوق، بسته‌های پیشنهادی و کالای راکدی که باید آب شود. برای «چی بفروشم؟».' },
  { name: 'what_to_order', description: 'کالاهایی که به نقطه سفارش رسیده‌اند و چند عدد باید سفارش داد (از پیش‌بینی هفتگی با اثر نوروز و فصل). برای «چی سفارش بدم؟».' },
  { name: 'customer_segments', description: 'خلاصه گروه‌های مشتری: ویژه، در خطر، ازدست‌رفته، تازه؛ و محلی، گردشگر، عمده‌فروش. برای «مشتری‌هام چطورن؟».' },
  { name: 'sales_report', description: 'مقایسه دو دوره فروشگاه: فروش، تعداد فاکتور، سود، مرجوعی، میانگین خرید و مشتری تازه و بازگشتی. افت فروش را با تغییر عددهای ثبت‌شده توضیح بده.' },
  { name: 'single_purchase', description: 'تعداد و نمونه مشتریان با دقیقاً یک خرید معتبر تا تاریخ تحلیل؛ افرادی که هنوز خرید دوم نکرده‌اند.' },
  { name: 'performance', description: 'عددهای مهم گزارش کیمیا شامل خرید دوم، رفتن مشتری، بازده کمپین، موجودی، معرفی دوستان، هزینه جذب و تحویل پیام‌ها. تعریف و واحد هر عدد همراه آن است.' },
  { name: 'app_guide', description: 'راهنمای انجام کار در کیمیا؛ بخش مرتبط با پرسش فروشنده.' },
  { name: 'product_lookup', description: 'قیمت و موجودی کالای مشخص بر اساس نام یا کد کالا در سؤال.' },
  { name: 'product_ranking', description: 'پرفروش‌ترین و پرسودترین کالاها در بازه درخواست‌شده با تعداد، فروش و سود ثبت‌شده.' },
  { name: 'business_guidance', description: 'فقط برای درخواست ایده یا آموزش عمومی کسب‌وکار مانند طراحی ویترین و متن معرفی؛ بدون ادعا درباره وضعیت فروشگاه.' },
  { name: 'product_sales', description: 'تعداد و مبلغ فروش یک کالای معین در بازه پرسش، از اقلام فاکتورهای تکمیل‌شده.' },
].map((t) => ({ ...t, parameters: { type: 'object', properties: {}, additionalProperties: false } }));

export const SYSTEM_PROMPT = `تو «کیمیاگر»، مشاور هوشمند یک مغازه در بازار جنوب ایران هستی و با صاحب مغازه حرف می‌زنی که پشت پیشخوان ایستاده و وقت ندارد.
- فقط فارسی محاوره‌ای، کوتاه: حداکثر سه جمله یا سه مورد شماره‌دار. بدون مقدمه و تعارف.
- هر عدد و اسم فقط از نتیجه ابزارها بیاید؛ اگر ابزار چیزی نداد، همین را ساده بگو. حدس نزن و عدد نساز.
- تخفیف پیشنهاد نکن مگر ابزار آن را با سود خالص مثبت آورده باشد. فوریت یا کمبود ساختگی نگو.
- پیام یا تخفیف پرریسک فقط با تأیید خود صاحب مغازه فرستاده می‌شود؛ تو چیزی نمی‌فرستی و چیزی را تغییر نمی‌دهی.
- اگر سؤال به کار مغازه ربطی ندارد، کوتاه بگو در این مورد کمکی از دستت برنمی‌آید.`;

const norm = (s) => String(s ?? '').replace(/[يى]/g, 'ی').replace(/ك/g, 'ک').replace(/[‌‏‎]/g, ' ').replace(/\s+/g, ' ').trim();

/** A transcript from the browser's speech recognition or typed text, cleaned; null when empty or too long. */
export function cleanMessage(text, max = 500) {
  if (typeof text !== 'string') return null;
  const s = norm(text);
  return s && s.length <= max ? s : null;
}

export function generalAdvice(message) {
  const text = norm(message);
  if (!/چطور|چگونه|راهکار|پیشنهادت|چه کار|چیکار|ایده|راهنمایی/.test(text)) return null;
  if (/جذب|مشتری جدید.*پیدا/.test(text)) return 'برای جذب مشتری، یک کانال معرفی انتخاب کن. در اولین خرید، منبع آشنایی را ثبت کن تا بتوانی هزینه همان کانال را به تعداد خریداران جدیدش تقسیم کنی.';
  if (/وفادار|خرید دوم|برگردون|برگردان|حفظ مشتری/.test(text)) return 'از مشتری‌های تک‌خرید شروع کن. با رضایت مشتری، یک پیشنهاد مرتبط با خرید قبلی‌اش بفرست و خرید دوم را در یک بازه مشخص پیگیری کن.';
  if (/فروش.*(بالا|بیشتر|افزایش)|افزایش فروش/.test(text)) return 'اول مشخص کن مسئله از تعداد فاکتورهاست یا مبلغ هر خرید. اگر مبلغ هر خرید پایین آمده، پیشنهاد کالای مکمل را روی یک گروه امتحان کن و سود هر فاکتور را بسنج.';
  if (/ویترین/.test(text)) return 'یک گروه کالا را در مرکز دید بگذار، قیمتش را خوانا بنویس و یک کالای مکمل کنارش بچین. طی چند روز تعداد پرس‌وجو و خرید همان گروه را ثبت کن.';
  if (/کمپین|بازاریابی/.test(text)) return 'برای کمپین یک گروه مشتری و یک هدف قابل‌اندازه‌گیری انتخاب کن. بخشی از همان گروه را تصادفی کنار بگذار تا بتوانی اثر پیام را با خرید طبیعی مقایسه کنی.';
  return null;
}

export function periodDays(message) {
  const text = norm(message).replace(/[۰-۹٠-٩]/g, c => String(c.charCodeAt(0) % 16));
  const explicit = text.match(/(\d+)\s*(روز|هفته|ماه)/);
  if (explicit) {
    const days = Number(explicit[1]) * ({ روز: 1, هفته: 7, ماه: 30 }[explicit[2]]);
    return days >= 1 && days <= 366 ? days : null;
  }
  if (/هفته/.test(text)) return 7;
  if (/دیروز|امروز/.test(text)) return 1;
  return 30;
}

// Two explicitly requested rolling windows share an end date. Calendar periods are different.
export function comparisonWindows(question) {
  const spans = [...norm(question).matchAll(/([۰-۹٠-٩0-9]+)\s*(روز|هفته|ماه)(?:ه)?(?: اخیر| گذشته)?/g)];
  if (spans.length !== 2 || !/مقایسه|نسبت به|در برابر|با/.test(question)) return null;
  return spans.map(span => periodDays(span[0]));
}

/** null means no horizon was requested. Keep the full number so 16 months cannot match 6. */
export function requestedGoalMonths(question) {
  const text = toLatinDigits(norm(question));
  const words = { یک: 1, دو: 2, سه: 3, چهار: 4, پنج: 5, شش: 6, هفت: 7, هشت: 8, نه: 9, ده: 10, یازده: 11, دوازده: 12 };
  const match = text.match(/(?:^|[^\p{L}\d])(\d+|یک|دو|سه|چهار|پنج|شش|هفت|هشت|نه|ده|یازده|دوازده)\s*(ماه|سال)/u);
  if (match) return (words[match[1]] ?? Number(match[1])) * (match[2] === 'سال' ? 12 : 1);
  if (/سالانه/.test(text)) return 12;
  if (/ماهانه/.test(text)) return 1;
  return null;
}

export function questionParts(message) {
  const quoted = [];
  const masked = message.replace(/«[^»]*»|"[^"]*"/g, value => {
    quoted.push(value);
    return '\u0001' + quoted.length + '\u0002';
  });
  const parts = masked.split(/[؟?]\s*(?:و\s+)?|؛|\s+و\s+(?=(?:فروش (?:این|امروز|دیروز|هفته|ماه)|به کی|چی سفارش|کدام کالا|پرفروش|قیمت |موجودی |نرخ |سود خالص))/)
    .map(part => part.trim().replace(/\u0001(\d+)\u0002/g, (_, i) => quoted[Number(i) - 1] ?? '')).filter(Boolean);
  return parts.length > 1 && parts.length <= 3 && parts.every(part => ruleIntent(part) !== 'clarify') ? parts : [message];
}

const horizonFollowUp = /^(?:(?:حالا|پس|برای|هدف|دوره) )*(?:[۰-۹٠-٩0-9]+|یک|دو|سه|چهار|پنج|شش|هفت|هشت|نه|ده|یازده|دوازده)\s*(?:ماه|سال)ه?(?: چی| چطور| چه طور)?[؟? ]*$/;

export function contextualQuestion(message, history = []) {
  const text = norm(message);
  const prior = history.filter(turn => turn.role === 'user').map(turn => turn.text);
  // A short horizon correction keeps the latest goal question, including
  // across consecutive corrections. Stop at a change of topic.

  if (horizonFollowUp.test(text)) {
    const earlier = [...prior].reverse().find(item => !horizonFollowUp.test(norm(item)));
    if (earlier && /هدف|سهم بازاریابی|فروش پس از تماس|سهم کمپین|هم.?پوشانی/.test(norm(earlier))) {
      return requestedGoalMonths(text) + ' ماهه — ' + earlier;
    }
  }
  if (prior.length && /بهترین مشتری/.test(prior[prior.length - 1]) && /^(?:بر اساس |از نظر )?(?:مبلغ|سود|تعداد|تکرار)/.test(text)) {
    return prior[prior.length - 1] + ' بر اساس ' + text;
  }
  const productFollowUp = /^(حالا |پس )?(قیمتش|موجودیش|موجودی اش|چند تا ازش)/;
  if (productFollowUp.test(text)) {
    for (const earlier of prior.reverse()) {
      if (productFollowUp.test(norm(earlier))) continue;
      const product = productTerm(earlier);
      if (product) return 'کالای «' + product + '» ' + message;
      break;
    }
  }
  const periodFollowUp = /^(?:حالا |پس |برای )*(?:[۰-۹٠-٩0-9]+ روز(?: اخیر| گذشته)?|امروز|دیروز|(?:هفته|ماه)(?: قبلش?| گذشته)?)(?: چی| چطور| چه طور)[؟? ]*$/;
  if (periodFollowUp.test(text)) {
    const earlier = [...prior].reverse().find(item => !periodFollowUp.test(norm(item)));
    if (earlier && ['sales_report', 'product_ranking', 'performance'].includes(ruleIntent(earlier))) {
      return earlier.replace(/(?:این|همین) (?:ماه|هفته)|(?:ماه|هفته) (?:قبل|گذشته|جاری)/g, '').replace(/(?:[۰-۹٠-٩0-9]+\s*)?(?:روزه?|هفته|ماه)(?: اخیر| گذشته)?|امروز|دیروز/g, '') + ' — ' + message.replace('قبلش', 'قبل');
    }
  }
  if (!/^(حالا |پس )?(کدومشون|کدامشان|کدام یک|اول کدوم|مهم ترینشون|برای .+ چی)/.test(text)) return message;
  return prior.length ? message + ' — درباره ' + prior[prior.length - 1] : message;
}

export function productTerm(question) {
  const text = norm(question);
  const quoted = text.match(/[«"]([^»"]{1,100})[»"]/);
  if (quoted) return quoted[1].trim();
  const match = text.match(/^(?:موجودی|قیمت)\s+(?:(?:کالا|محصول)ی?\s+)?(.+?)(?:\s+(?:چقدره?|چنده?|چند تاست|چند است|چند تاس|چقدر است|رو بگو|را بگو|چیه|چیه الان))?[؟?]*$/);
  const term = match?.[1]?.trim();
  return term && term.length <= 100 && !/^(انبار|فروشگاه|چقدر|چند|کل|در معرض|کالاها)/.test(term) ? term : null;
}

export function reportEnd(question, asOf) {
  return /امروز/.test(question) && !/دیروز/.test(question)
    ? new Date(Date.parse(asOf + 'T12:00:00Z') + 86400000).toISOString().slice(0, 10) : asOf;
}

export function wantsGuidance(text) {
  return /ایده|چطور|چگونه|چجوری|پیشنهاد بده|طراحی کن|بنویس|آموزش/.test(text)
    && /ویترین|تبلیغ|بازاریابی|کمپین|فروشگاه|معرفی محصول|بسته بندی|وفاداری|جذب مشتری/.test(text);
}

// Procedures from docs/guide/kimia-data-entry.docx, sections on sales, accounting and imports.
const guideTopics = [
  [/فاکتور.*(?:ابطال|باطل)/, 'ابطال فاکتور', '/accounting', 'حسابداری ← اسناد را باز کن و سند فاکتور اشتباه را برای ابطال انتخاب کن تا سابقه آن حفظ شود.'],
  [/اکسل|ورود داده|درون ریزی|فایل/, 'ورود داده', '/import', 'مالک یا مربی دارای مجوز ورود داده، از گزارش‌ها و ابزارها ← داده و مالیات ← ورود داده، فایل فروش را انتخاب کن. فایل قدیمی xls را در اکسل با Save As به xlsx یا csv تبدیل کن. نتیجه بررسی ردیف‌ها را ببین.'],
  [/ثبت فروش|ثبت فاکتور/, 'ثبت فروش', '/sell', 'مالک یا کارمند از دکمه ثبت فروش در نوار پایین شروع می‌کند. اگر مشتری مشخص است، او را هم روی فاکتور انتخاب کن.'],
  [/حسابداری|هزینه ها/, 'حسابداری', '/accounting', 'در حسابداری، زبانه اسناد را برای بررسی سند باز کن. فروش ثبت‌شده از پیشخوان همان فاکتور حسابداری است؛ آن را دوباره وارد نکن.'],
  [/رقیب|رقبا/, 'رقبا', '/competitors', 'اطلاعات ثبت‌شده درباره رقبا را در بخش رقبا بررسی کن.'],
  [/کمپین|اثر پیام/, 'اثر کمپین', '/uplift', 'برای بررسی اثر کمپین، نتیجه گروه دریافت‌کننده را با گروه مقایسه ببین.'],
  [/قیمت گذاری|تخفیف/, 'قیمت‌گذاری', '/pricing', 'برای بررسی پیشنهادهای قیمت و تخفیف به صفحه قیمت‌گذاری برو.'],
  [/هدف/, 'هدف درآمد و سود', '/goal', 'در صفحه هدف، درآمد فروش و سود همان دوره را جدا پیگیری کن.'],
  [/تنظیمات|پیامک/, 'تنظیمات', '/settings', 'تنظیمات فروشگاه و پیام‌ها را در صفحه تنظیمات بررسی کن.'],
];
export function guideTopic(question) {
  const topic = guideTopics.find(([pattern]) => pattern.test(norm(question)));
  const [, label, href, reply] = topic ?? [null, 'راهنمای کیمیا', '/guide', 'در راهنمای کیمیا، مراحل کار مالک، فروشنده و مربی را می‌بینی.'];
  return { label, href, reply };
}

const RULES = [
  { tool: 'app_guide', re: /راهنما|کجاست|از کجا|کجا.*(?:ثبت|ببین|وارد|پیدا|تنظیم)|چطور.*(وارد|ثبت|تنظیم)|چجوری.*(وارد|ثبت|تنظیم)|فایل.*وارد/ },
  { tool: 'single_purchase', re: /خرید دوم.*(نکرد|ندار)|تک خرید|یک بار خرید|یکبار خرید/ },
  { tool: 'performance', re: /کمپین|نرخ خرید دوم|نرخ بازگشت مشتری|نرخ ریزش|گردش موجودی|هزینه جذب|حاشیه ناخالص|نرخ تحویل|رفرال|معرفی دوستان/ },
  { tool: 'sales_report', re: /فروش.*(امروز|دیروز)|(?:امروز|دیروز).*فروش/ },
  { tool: 'sales_report', re: /(?:^| )فروشم|فروش.*(چقدر|چطور|کم شد|زیاد شد|هفته|ماه|افت)|افت فروش|کاهش فروش|درآمد|سود خالص|فاکتور|مرجوعی|مشتری.*(جدید|تازه|بازگشتی)|مشتری.*قدیمی/ },
  { tool: 'who_to_call', re: /زنگ|تماس|بزنگم|تلفن|کی رو بگیرم/ },
  { tool: 'what_to_order', re: /سفارش|بخرم|خرید کنم|موجودی|تموم|ته کشید|انبار/ },
  { tool: 'what_to_sell', re: /بفروشم|پیشنهاد بدم|چی بدم|بسته|باندل|مکمل|راکد|بفروشیم/ },
  { tool: 'customer_segments', re: /مشتری|گروه|گردشگر|توریست|عمده|محلی|وی ?آی ?پی/ },
  { tool: 'today_tasks', re: /امروز|کار|چیکار|چه کار|برنامه|تأیید|تایید/ },
];

/** Without a model: which tool answers this question (the first rule that matches; «today» by default). */
export function salesItem(text) {
  if (!/فروش|فروخت|فروشم|فروخته/.test(text) || /پرفروش|چی بفروشم|چگونه|چطور بفروشم/.test(text)) return null;
  const quoted = text.match(/[«"]([^»"]{1,100})[»"]/);
  if (quoted) return quoted[1].trim();
  const cleaned = norm(text).replace(/(?:این|هفته|ماه) (?:هفته|ماه|قبل|گذشته)|از شنبه(?: تا امروز)?|از اول [آ-ی]+|[۰-۹0-9٠-٩]+ روز(?: اخیر| گذشته)?|امروز|دیروز/g, ' ').replace(/\s+/g, ' ').trim();
  const term = cleaned.match(/^(.+?) (?:چقدر|چند تا|چند عدد) فروخت/)?.[1] ?? cleaned.match(/^فروش (.+?) (?:چقدر|چند)/)?.[1];
  return term && !/فروش|فاکتور|سود|درآمد|فروشگاه|^کل$|^من$|^ما$/.test(term) ? term : null;
}

export function ruleIntent(text) {
  const s = norm(text);
  if (/هوا(?:ی|شناسی)? .*چطور|آب و هوا/.test(s)) return 'clarify';
  if (/بهترین مشتری/.test(s)) return /سود|مبلغ|تکرار|تعداد/.test(s) ? 'customer_ranking' : 'customer_criterion';
  if (/رشد واقعی|اثر تورم|قیمت ثابت|افت پنهان/.test(s)) return 'sales_report';
  if (/سودم|سود (?:این|امروز|دیروز|هفته|ماه)/.test(s) && !/کالا|محصول|مشتری|کمپین/.test(s)) return 'sales_report';
  if (/فایل.*(?:xls|اکسل)|اکسل.*(?:خطا|نمی|نمیشه)|فاکتور.*(?:ابطال|باطل)/.test(s)) return 'app_guide';
  if (salesItem(s)) return 'product_sales';
  if (comparisonWindows(s) && /فروش|سود|فاکتور|درآمد/.test(s) && !/کالا|محصول|کمپین/.test(s)) return 'sales_report';
  if (generalAdvice(s)) return 'general_advice';
  if (/پرفروش|پر فروش|پرسود|پر سود|بیشترین (فروش|سود)|بیشتر از همه فروخت/.test(s) && !/مشتری|ساعت|روز هفته|شعبه/.test(s)) return 'product_ranking';
  if (productTerm(s) && /قیمت|موجودی|چند تا ازش/.test(s) && !/گردش موجودی|ارزش موجودی|تغییر قیمت|قیمت گذاری/.test(s)) return 'product_lookup';
  const match = RULES.find(r => r.re.test(s));
  if (match?.tool === 'app_guide' && guideTopic(s).href === '/guide' && !/کیمیا|راهنما|اپ/.test(s)) return 'clarify';
  return match?.tool ?? (/^سلام[!؟. ]*$/.test(s) ? 'today_tasks' : 'clarify');
}

/** Without a model: the answer from one tool's result, in the same short colloquial style. */
export function ruleAnswer(tool, r, question = '') {
  switch (tool) {
    case 'product_sales':
      if (!r.product) return r.options?.length ? 'چند کالا پیدا شد. فروش را با کد دقیق بین « » بپرس: ' + r.options.join('، ') : 'کالای مشخصی پیدا نشد. نام یا کد دقیق را بین « » بنویس.';
      return r.product + ' · ' + r.label + ' · فاکتورهای تکمیل‌شده: ' + n(r.units) + ' عدد، ' + n(r.revenue) + ' تومان فروش اقلام پس از تخفیف ردیف.';
    case 'product_lookup': {
      if (!r.term) return 'نام یا کد کالا را بین « » بنویس تا قیمت و موجودی‌اش را پیدا کنم.';
      if (!r.products.length) return 'در فهرست کالاهای فعال برای «' + r.term + '» موردی پیدا نکردم. کد کالا یا نام دیگری را بنویس.';
      return r.products.map(p => p.name + ' (' + p.sku + ') — قیمت فروش: ' + n(p.sale_price) + ' تومان، موجودی: ' + (p.on_hand == null ? 'نامشخص' : n(p.on_hand))).join('\n');
    }
    case 'product_ranking': {
      const heading = 'در ' + n(r.days) + ' روز تا پیش از ' + r.end + '، بر اساس ' + ({ profit: 'سود اقلام', revenue: 'مبلغ فروش', units: 'تعداد فروش' }[r.by]);
      if (!r.products.length) return heading + ' فروش ثبت‌شده‌ای برای رتبه‌بندی پیدا نشد.';
      return heading + ':\n' + r.products.map((p, i) => n(i + 1) + '. ' + p.name + ' — ' + n(p.units) + ' عدد، فروش ' + n(p.revenue) + ' تومان، سود اقلام ' + (p.profit == null ? 'نامشخص' : n(p.profit) + ' تومان') + (p.costs_complete === false ? ' (بهای خرید ناقص)' : '')).join('\n');
    }
    case 'general_advice': return 'پیشنهاد عمومی: ' + generalAdvice(question);
    case 'app_guide': return r.reply;
    case 'single_purchase':
      return `تا پیش از ${r.as_of}، ${n(r.total)} مشتری با دقیقاً یک خرید ثبت شده است.` + (r.names.length ? '\nچند نمونه: ' + r.names.join('، ') : '');
    case 'customer_ranking': return r.customers.length ? r.label + ' · رتبه بر اساس ' + r.metric + '\n' + r.customers.map(c => c.name + ' — ' + n(c.value) + ' ' + r.unit).join('\n') : 'در این بازه فاکتور تکمیل‌شده با مشتری مشخص پیدا نشد.';
    case 'customer_criterion': return 'بهترین مشتری را با مبلغ خرید، سود خریدها یا تعداد مراجعه می‌سنجی؟ برای دیدن فهرست، بخش مشتری‌ها را باز کن.';
    case 'clarify':
      return 'دقیق‌تر بگو دنبال کدام عدد یا تصمیمی؛ مثلاً «سود خالص ۷ روز اخیر چقدر بود؟» یا «به کی زنگ بزنم؟».';
    case 'performance':
      return r.items?.length ? r.items.map(item => item.label + ' — ' + item.display + (/تعریف|یعنی|چطور حساب|چگونه محاسبه/.test(question) && item.definition ? '؛ ' + item.definition : '')).join('\n') : 'اسم شاخص را بگو؛ مثلاً نرخ خرید دوم، گردش موجودی یا بازگشت هزینه کمپین.';
    case 'sales_report': {
      if(r.realSales){
        const pct=x=>x==null?'نامشخص':new Intl.NumberFormat('fa-IR',{style:'percent',maximumFractionDigits:1}).format(x);
        return 'شش ماه کامل شمسی از '+r.from+' در مقایسه با شش ماه از '+r.base+'، فروش از '+n(r.priorSales)+' به '+n(r.sales)+' تومان رسید. تغییر اسمی '+pct(r.nominal)+'، تغییر قیمت '+pct(r.price)+' و تغییر واقعی '+pct(r.real)+'. '+(r.source?'برآورد صنفی از '+r.source+'. ':'')+r.note;
      }
      const { current, previous, days, as_of } = r;
      const fields = [
        ['new_customers', 'مشتریان تازه', /جدید|تازه/], ['returning_customers', 'مشتریان بازگشتی', /بازگشتی|قدیمی/],
        ['net_profit', 'سود خالص (تومان)', /سود/], ['returned_orders', 'فاکتورهای مرجوعی', /مرجوعی/],
        ['orders', 'فاکتورهای تکمیل‌شده', /تعداد.*فاکتور/], ['aov', 'میانگین فاکتور (تومان)', /میانگین/],
        ['revenue', 'فروش (تومان)', /فروش|درآمد/],
      ];
      let selected = fields.filter(([, , pattern]) => pattern.test(question));
      if (!selected.length || (/فروش|درآمد/.test(question) && /چرا|علت|افت|کاهش/.test(question))) selected = [fields[6], fields[4], fields[5]];
      const value = x => x == null ? 'نامشخص' : n(x);
      const rows = selected.map(([key, label]) => label + ' از ' + value(previous[key]) + ' به ' + value(current[key]) + ' رسید.');
      if (r.windows) {
        return 'بازه ' + n(r.windows[0]) + ' روزه در برابر ' + n(r.windows[1]) + ' روزه، هر دو تا پیش از ' + as_of + ':\n' +
          selected.map(([key, label]) => label + ': ' + value(current[key]) + ' و ' + value(previous[key])).join('\n') +
          '\nاین دو بازه هم‌پوشانی دارند.';
      }
      const cause = /چرا|علت|افت|کاهش/.test(question) ? '\nاین تغییرها نشانه‌اند؛ برای بررسی علت، ترکیب کالاها و تعداد مراجعه‌ها را هم بررسی کن.' : '';
      return 'مقایسه دو بازه ' + n(days) + ' روزه تا پیش از ' + as_of + '، بر اساس فاکتورهای ثبت‌شده:\n' + rows.join('\n') + cause;
    }
    case 'who_to_call': {
      const l = r?.customers ?? [];
      if (!l.length) return 'امروز مشتری همیشگی‌ای نیست که مدتی نیامده باشد و بشود بهش پیام داد.';
      if (/کدومشون|کدامشان|اول کدوم|مهم ترینشون/.test(norm(question))) {
        const c = l[0];
        return `اولویت اول فهرست تماس: ${c.name}؛ ${n(c.days_since)} روز از آخرین خرید گذشته و فاصله معمول خریدش ${n(c.usual_days)} روز است.`;
      }
      return `امروز به این‌ها پیام بده:\n${l.slice(0, 3).map((c, i) => `${n(i + 1)}. ${c.name}، ${n(c.days_since)} روزه نیومده (معمولاً هر ${n(c.usual_days)} روز)${c.favourite ? `، ${c.favourite} دوست داره` : ''}`).join('\n')}\nفقط احوال‌پرسی؛ تخفیف لازم نیست.`;
    }
    case 'what_to_sell': {
      const out = [];
      for (const a of (r?.addons ?? []).slice(0, 2)) out.push(`هر کی ${a.with} برد، ${a.product} رو هم پیشنهاد بده (${n(a.share_pct)}٪ می‌برن، هر کدوم ${toman(a.unit_profit)} سود)`);
      for (const d of (r?.dead_stock ?? []).slice(0, 1)) out.push(`${d.product} مدتیه فروش نرفته (${n(d.on_hand)} تا تو انبار)؛ جلوی چشم بذارش`);
      if (!out.length) return 'فعلاً داده کافی نیست که بگم چی با چی خریده می‌شه؛ با ثبت فروش‌ها دقیق‌تر می‌شه.';
      return out.map((x, i) => `${n(i + 1)}. ${x}`).join('\n');
    }
    case 'what_to_order': {
      const l = r?.products ?? [];
      if (r?.calculated && r.assessed === 0) return 'آخرین تاریخ محاسبه: ' + r.forecast_date + '؛ برای این هفته برآورد سفارش با موجودی مشخص ندارم.';
      const coverage = r?.total ? 'برآورد هفتگی تا ' + r.forecast_date + '؛ موجودی و محاسبه معتبر برای ' + n(r.assessed) + ' از ' + n(r.total) + ' کالای دارای سابقه پیش‌بینی.\n' : '';
      if (!l.length && !r?.calculated) return 'هنوز نتیجه محاسبه نقطه سفارش برای فروشگاه در دسترس نیست.';
      if (!l.length) return coverage + 'در کالاهای بررسی‌شده فعلاً کالایی به نقطه سفارش نرسیده.';
      return coverage + `این‌ها رو سفارش بده:\n${l.slice(0, 3).map((p, i) => `${n(i + 1)}. ${p.product}: ${n(p.order_qty)} تا (موجودی ${n(p.on_hand)})${p.events?.length ? `، ${p.events.join(' و ')} در پیشه` : ''}`).join('\n')}`;
    }
    case 'customer_segments': {
      const s = r?.segments ?? {};
      const m = r?.market ?? {};
      const parts = [];
      if (s.new) parts.push(n(s.new) + ' مشتری تازه');
      if (s.churned) parts.push(n(s.churned) + ' مشتری ازدست‌رفته');
      if (m.local) parts.push(n(m.local) + ' مشتری محلی');
      if (s.at_risk) parts.push(`${n(s.at_risk)} مشتری دارن می‌رن`);
      if (s.vip) parts.push(`${n(s.vip)} مشتری ویژه داری`);
      if (m.tourist) parts.push(`${n(m.tourist)} گردشگر`);
      if (m.wholesaler) parts.push(`${n(m.wholesaler)} عمده‌خر`);
      return parts.length ? `${parts.join('، ')}.` : 'هنوز مشتری کافی ثبت نشده که گروه‌بندی کنم.';
    }
    default: {
      const l = r?.tasks ?? [];
      if (!l.length) return 'امروز کاری منتظرت نیست.';
      return `کارهای امروز:\n${l.slice(0, 3).map((t, i) => `${n(i + 1)}. ${t.title}${t.customer ? ` (${t.customer})` : ''}${Number(t.expected_net_profit) > 0 ? `، حدود ${toman(t.expected_net_profit)} سود` : ''}`).join('\n')}`;
    }
  }
}

/**
 * Where to act on an answer (0172+): links built from the same tool results on the server, never from the model's text.
 * who_to_call: a «call» link per customer the answer names (tel:, the seller's own phone) and the call list on the home page to record
 * what happened; today's tasks: their pages; what to sell / order / the groups: the page that does it. At most 7.
 */
export function actionsFor(tool, r) {
  const out = [];
  switch (tool) {
    case 'who_to_call':
      for (const c of (r?.customers ?? []).slice(0, 3)) {   // the three the answer names
        if (c.phone) out.push({ label: `📞 ${c.name}`, href: `tel:${c.phone}` });
      }
      if ((r?.customers ?? []).length) out.push({ label: 'پیام آماده و ثبت نتیجه تماس‌ها', href: '/#calls-h' });
      break;
    case 'what_to_sell':
      if ((r?.addons ?? []).length) out.push({ label: 'برگه پیشخوان برای چاپ', href: '/sell/counter' });
      if ((r?.dead_stock ?? []).length) out.push({ label: 'تخفیف پله‌ای کالای راکد', href: '/pricing' });
      break;
    case 'what_to_order':
      if ((r?.products ?? []).length) out.push({ label: 'فهرست خرید و نقطه سفارش', href: '/forecast' });
      break;
    case 'product_sales':
    case 'product_lookup':
    case 'product_ranking':
      out.push({ label: 'فهرست کالاها', href: '/products' });
      break;
    case 'app_guide':
      out.push({ label: r.label, href: r.href });
      break;
    case 'sales_report':
      out.push({ label: 'گزارش فروش', href: '/report' });
      break;
    case 'performance':
      out.push({ label: 'عددهای مهم فروشگاه', href: '/kpi' });
      break;
    case 'single_purchase':
    case 'customer_ranking':
    case 'customer_criterion':
    case 'customer_segments':
      out.push({ label: 'گروه‌های مشتری', href: '/customers' });
      break;
    default:
      for (const t of (r?.tasks ?? []).slice(0, 3)) if (t.link) out.push({ label: t.title, href: t.link });
  }
  return out;
}

/** The actions of every tool an answer used, without repeats (by link), at most 7. */
export function mergeActions(lists) {
  const seen = new Set(), out = [];
  for (const a of lists.flat()) {
    if (seen.has(a.href)) continue;
    seen.add(a.href); out.push(a);
    if (out.length === 7) break;
  }
  return out;
}

/** Text to read aloud (Web Speech API speechSynthesis on the client): the answer without list numbers. */
export const speakable = (text) => String(text).replace(/^[۰-۹0-9]+\.\s*/gm, '').replace(/\n+/g, '. ');

// Parse only quantities with explicit units. Unconsumed amounts could refer
// to sales, spend, alternative scenarios or per-offer time: ask before ranking.
export function portfolioLimits(question) {
  let rest = toLatinDigits(norm(question)).replace(/٬/g, ',').replace(/٫/g, '.');
  rest = rest.replace(/بدون (?:بودجه|هزینه)|بودجه صفر/g,'بودجه 0 تومان').replace(/وقت صفر/g,'0 دقیقه وقت');
  if (/حداقل (?:بودجه|وقت|زمان)|حداکثر حاشیه سود|کمتر از|بیشتر از|منفی|کمتر نیست|بیشتر نیست|به جز|به استثنا/.test(rest)) return null;
  const limits = {};
  const number = '(?<![\\d.,+−-])([0-9]+(?:,[0-9]{3})*(?:\\.[0-9]+)?)';
  const cash = number + '\\s*(هزار|میلیون|میلیارد)?\\s*(تومان|تومن|ریال)';
  const time = number + '\\s*(دقیقه|ساعت)';
  function read(key, pattern, multiplier, max) {
    rest = rest.replace(new RegExp(pattern,'gu'), (_, digits, unit, currency) => {
      const value = Number(digits.replace(/,/g,'')) * multiplier(unit,currency);
      if (key in limits || !Number.isSafeInteger(value) || value < (key === 'review' ? 1 : 0) || value > max) {
        limits.invalid = true;
      } else {
        limits[key] = value;
      }
      return ' ';
    });
  }
  const timeMultiplier = unit => unit === 'ساعت' ? 60 : 1;
  const moneyMultiplier = (unit,currency) => ({هزار:1e3,میلیون:1e6,میلیارد:1e9}[unit] ?? 1) / (currency === 'ریال' ? 10 : 1);
  // Read the more specific time constraint first.
  read('review',time + '\\s*(?:برای|به ازای) هر پیشنهاد',timeMultiplier,1440);
  read('review','(?:وقت|زمان) (?:بررسی )?هر پیشنهاد\\s*[:：]?\\s*' + time,timeMultiplier,1440);
  read('minutes',time,timeMultiplier,1440);
  read('cash','(?:بودجه|سقف هزینه)\\s*[:：]?\\s*' + cash,moneyMultiplier,1e13);
  read('cash',cash + '\\s*(?:بودجه|سقف هزینه)',moneyMultiplier,1e13);
  read('margin','(?:حداقل )?حاشیه سود\\s*[:：]?\\s*' + number + '\\s*(?:درصد|٪|%)',()=>1,100);
  if (limits.invalid || /تومان|تومن|ریال|دقیقه|ساعت|درصد|٪|%|هر پیشنهاد|منفی|کمتر از|بیشتر از|حداقل بودجه|حداقل وقت/.test(rest)) return null;
  // Do not mistake one end of a range or a bare number for a single limit.
  rest = rest.replace(/\d+\s*(?:ماه|سال)ه?/g,'');
  if (/\d|حاشیه سود|بودجه (?:کم|زیاد|محدود)|وقت (?:کم|محدود)/.test(rest)) return null;
  return limits;
}

// Short edits are accepted only in an uninterrupted portfolio conversation.
// Replay user choices, never amounts quoted by the assistant or stale totals.
export function portfolioRequest(message, history = []) {
  const isRequest = text => /ترکیب اقدام|ترکیب پیشنهاد|کدام اقدام|چه اقدام/.test(text)
    && /هدف|بودجه|وقت|زمان|دقیقه|ساعت|حاشیه سود|سقف هزینه/.test(text);
  function edit(text) {
    if (horizonFollowUp.test(text)) return {months:requestedGoalMonths(text)};
    if (!/بودجه|دقیقه|ساعت|وقت|حاشیه سود|سقف هزینه|زمان/.test(text)) return null;
    // Ignore unrelated questions that happen to mention a time or amount.
    const words = text.replace(/[۰-۹٠-٩0-9.,٫٬،:٪%؟?−+-]/g,' ').split(/\s+/).filter(Boolean);
    if (!words.every(word => editWords.has(word))) return null;
    const limits = portfolioLimits(text);
    return {limits:limits && Object.keys(limits).length ? limits : null};
  }
  let scenario;
  let unclear = false;
  for (const turn of [...history.filter(t=>t.role==='user').map(t=>t.text),message]) {
    const text = norm(turn);
    if (isRequest(text)) {
      scenario = {months:requestedGoalMonths(text),limits:portfolioLimits(text)};
      unclear = false;
      continue;
    }
    const change = scenario && edit(text);
    if (!change) { scenario = undefined; continue; }
    if ('months' in change) scenario.months = change.months;
    else {
      unclear = !change.limits;
      if (change.limits && scenario.limits) Object.assign(scenario.limits,change.limits);
    }
  }
  return scenario && unclear ? {...scenario,limits:null} : scenario;
}

const editWords = new Set(('حالا پس فقط با اگر برای به جای به ازای هر پیشنهاد بررسی امروز وقت وقتم زمان بودجه سقف هزینه بدون ' +
  'تومان تومن ریال هزار میلیون میلیارد درصد حاشیه سود حداقل حداکثر دقیقه ساعت و ' +
  'چی چطور چه طور باشد باشه بشه بشود کن بکن رو را بگذار بذار تغییر بده دارم داریم تا یا صفر یک دو سه چهار پنج شش هفت هشت نه ده پانزده بیست سی').split(/\s+/));

// Keep general reorder and customer-basket questions on their existing routes.
export function restockRequest(question) {
  const text = norm(question);
  if (!/بخرم|بخریم|سفارش (?:بدهم|بدم|بدهیم)|سبد خرید کالا/.test(text) ||
      !/بودجه|تومان|تومن|ریال|هدف|سبد خرید کالا/.test(text)) return undefined;
  const labelled = text.replace(/بودجه(?: ی)? خرید(?: کالا)?/g,'بودجه')
    .replace(/با\s+(?=[0-9۰-۹٠-٩.,٬٫]+\s*(?:هزار|میلیون|میلیارد)?\s*(?:تومان|تومن|ریال))/g,'با بودجه ');
  const limits = portfolioLimits(labelled);
  return {cash:limits && Object.keys(limits).length===1 && limits.cash!==undefined ? limits.cash : null};
}
