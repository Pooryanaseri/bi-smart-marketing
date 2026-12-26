export type Product = {
  id: string;
  name: string;
  category: string;
  price: number;
  stock: number | null;
  sold: number;
};
export const angles = {
  discover: 'معرفی کالا',
  guide: 'راهنمای خرید',
  gift: 'انتخاب هدیه',
  ask: 'گفت‌وگو',
  event: 'مناسبت',
  return: 'خبر موجودی',
};
export const voices = { warm: 'صمیمی', editorial: 'روایی', plain: 'کوتاه' };
export const media = {
  instagram: 'اینستاگرام',
  telegram: 'تلگرام',
  bale: 'بله',
  whatsapp: 'واتساپ',
  sms: 'پیامک',
};
export type Medium = keyof typeof media;
export type Intent = keyof typeof angles;
export type Voice = keyof typeof voices;
export type Slide = { headline: string; body: string; cta: string };
const fa = new Intl.NumberFormat('fa-IR');
export function clean(s: string) {
  return s
    .replace(/[\u0000-\u001f\u202a-\u202e\u2066-\u2069]/g, ' ')
    .replace(/\s+/g, ' ')
    .trim();
}
export function amount(n: number) {
  return n > 0 ? fa.format(n) + ' تومان' : '';
}
function advice(p: Product) {
  const v = p.name + ' ' + p.category;
  if (/جوراب/.test(v))
    return [
      'سایز مناسب را پیدا کنید',
      'بازهٔ سایز روی بسته را با شماره کفش خود مقایسه کنید.',
      'عکس بسته را بخواهید',
      'برای ورزش می‌خواهید یا استفادهٔ روزانه؟',
    ];
  if (/انگشتر/.test(v))
    return [
      'اندازهٔ درست انگشتر',
      'قطر داخلی انگشتر مناسب همان انگشت را به میلی‌متر اندازه بگیرید.',
      'قطر داخلی را بفرستید',
      'برای کدام انگشت در نظر دارید؟',
    ];
  if (/کیف دستی|کیف دوشی|کوله/.test(v))
    return [
      'چه چیزهایی همراه شماست؟',
      'ابعاد بزرگ‌ترین وسیله‌ای را که همراه دارید با فضای داخل کیف بسنجید.',
      'ابعاد داخلی را بپرسید',
      'کدام وسیله باید حتماً در کیف جا شود؟',
    ];
  if (/عینک/.test(v))
    return [
      'عرض قاب را بسنجید',
      'اندازه‌های نوشته‌شده روی دستهٔ عینک فعلی را با این قاب مقایسه کنید.',
      'اندازهٔ قاب را بپرسید',
      'قاب باریک را می‌پسندید یا پهن؟',
    ];
  if (/شال |روسری/.test(v))
    return [
      'پیش از انتخاب رنگ',
      'رنگ این مدل را در نور روز، کنار لباسی که در نظر دارید مقایسه کنید.',
      'عکس نور روز را بخواهید',
      'با چه رنگ لباسی می‌خواهید بپوشید؟',
    ];

  if (/النگو/.test(v))
    return [
      'اندازه را از کجا بگیریم؟',
      'برای مقایسه، قطر داخلی النگویی را که راحت می‌پوشید اندازه بگیرید.',
      'اندازه دلخواهتان را بفرستید',
      'قطر داخلی مدل فعلی‌تان را می‌دانید؟',
    ];
  if (/دستبند|پابند/.test(v))
    return [
      'اندازه‌ای که راحت می‌نشیند',
      'دور مچ را با متر نرم بگیرید و مقدار آزادی دلخواه را هم بگویید.',
      'دور مچ را بفرستید',
      'مدل آزاد را می‌پسندید یا چسبان؟',
    ];
  if (/طلا|جواهر|پلاک|زنجیر|انگشتر|گردنبند|گوشواره/.test(v))
    return [
      'جزئیات کوچک، تفاوت بزرگ',
      'وزن، اجرت و قیمت نهایی را برای یک مدل کنار هم مقایسه کنید.',
      'ریز قیمت را بخواهید',
      'برای استفاده روزمره می‌خواهید یا یک مناسبت؟',
    ];
  if (/کفش/.test(v))
    return [
      'قبل از انتخاب سایز',
      'طول هر دو پا را اندازه بگیرید و پای بزرگ‌تر را ملاک قرار دهید.',
      'طول پا را بفرستید',
      'برای پیاده‌روی می‌خواهید یا مهمانی؟',
    ];
  if (/پوشاک|لباس|مانتو|شلوار|پیراهن|تیشرت|تی‌شرت/.test(v))
    return [
      'اندازه، فراتر از یک عدد',
      'اندازه‌های مدل را با لباسی که در آن راحتید مقایسه کنید.',
      'جدول اندازه را بخواهید',
      'چه اندازه و رنگی را ترجیح می‌دهید؟',
    ];
  if (/عطر|آرایش|پوست|کرم|بهداشت/.test(v))
    return [
      'قبل از انتخاب، برچسب را ببینید',
      'ترکیبات و روش استفاده را با نیازتان تطبیق دهید.',
      'عکس برچسب را بخواهید',
      'کدام ویژگی برایتان مهم‌تر است؟',
    ];
  if (/منزل|خانه|ظرف|آشپز|دکور|مبل|فرش/.test(v))
    return [
      'اول جا، بعد انتخاب',
      'ابعاد فضای خانه را یادداشت کنید و با ابعاد کالا بسنجید.',
      'ابعاد دقیق را بپرسید',
      'برای چه فضایی در نظرش دارید؟',
    ];
  if (/قهوه|چای|خوراک|شیرین|شکلات/.test(v))
    return [
      'سلیقه شما کدام است؟',
      'وزن بسته و ترکیبات را کنار قیمت مقایسه کنید.',
      'درباره طعم بپرسید',
      'چه طعم‌هایی را بیشتر دوست دارید؟',
    ];
  return [
    'دو سؤال پیش از خرید',
    'کجا از آن استفاده می‌کنید و کدام ویژگی برایتان ضروری است؟',
    'برای مقایسه پیام بدهید',
    'به چه منظوری می‌خواهید از آن استفاده کنید؟',
  ];
}
export function generate(
  p: Product,
  store: string,
  medium: Medium,
  intent: Intent,
  voice: Voice,
  event: string,
  showPrice: boolean,
  variant = 0,
  fact = '',
) {
  const name = clean(p.name),
    brand = clean(store),
    occasion = clean(event);
  const [tip, detail, ask, question] = advice(p);
  const out = p.stock != null && p.stock <= 0;
  const price = showPrice && !out ? amount(p.price) : '';
  const kind = out ? 'return' : intent;
  const ideas: Record<Intent, [string, string, string]> = {
    discover: [name, question, 'جزئیات را بپرسید'],
    guide: [tip, detail, ask],
    gift: [
      'برای کسی که می‌شناسید',
      'هدیه را از یک عادت یا علاقه او شروع کنید.',
      'برای انتخاب هدیه پیام بدهید',
    ],
    ask: [variant ? 'انتخاب شما چیست؟' : 'از سلیقه‌تان بگویید', question, 'پاسختان را بفرستید'],
    event: [
      occasion || 'برای یک روز به‌یادماندنی',
      'پیش از سفارش، زمان تحویل را با تاریخ موردنظرتان بسنجید.',
      'زمان تحویل را بپرسید',
    ],
    return: [
      name,
      out
        ? 'فعلاً موجود نیست. برای پیگیری تأمین دوباره پیام بدهید.'
        : 'قبل از مراجعه، موجودی این مدل را بررسی کنید.',
      'درباره موجودی بپرسید',
    ],
  };
  const [headline, body, cta] = ideas[kind];
  const feature = out ? '' : clean(fact);
  const hooks: Record<Intent, string> = {
    discover: variant ? 'اگر ' + name + ' را انتخاب کنید، اولین بار کجا از آن استفاده می‌کنید؟' : question,
    guide: variant ? 'وقت مقایسه، از کجا شروع کنیم؟' : tip,
    gift: variant ? 'چه چیزی در زندگی روزمره‌اش کم دارد؟' : 'آخرین بار از چه چیزی با ذوق حرف زد؟',
    event: variant
      ? 'برای ' + (occasion || 'این مناسبت') + ' چقدر فرصت دارید؟'
      : 'برای ' + (occasion || 'مناسبت پیش رو') + ' چه برنامه‌ای دارید؟',
    ask: variant ? 'فقط یک ویژگی را می‌توانید انتخاب کنید. کدام؟' : question,
    return: out ? 'این مدل فعلاً موجود نیست.' : 'قصد مراجعه دارید؟',
  };
  const phrase =
    kind === 'discover'
      ? detail
      : kind === 'ask'
        ? 'اگر بین دو مدل مردد هستید، نام هر دو را برایمان بنویسید.'
        : out
          ? 'برای پیگیری تأمین دوباره پیام بدهید.'
          : body;
  const product = [name, feature, price].filter(Boolean).join(' · ');
  const next =
    medium === 'instagram'
      ? 'در دایرکت «' + name + '» را بنویسید.'
      : medium === 'whatsapp'
        ? 'نام مدل را در پاسخ همین پیام بفرستید.'
        : cta + '.';
  const intro =
    voice === 'editorial'
      ? ['از مجموعهٔ ' + brand, product, hooks[kind] + ' ' + phrase]
      : voice === 'warm'
        ? [hooks[kind], phrase, product]
        : [product, body];
  const caption =
    medium === 'sms'
      ? [brand, product, out ? 'فعلاً موجود نیست.' : cta].join(' · ')
      : [...intro, next, voice === 'editorial' ? '' : brand]
          .filter(Boolean)
          .join(medium === 'whatsapp' ? '\n' : '\n\n');
  const reply = out
    ? 'سلام، ' + name + ' در حال حاضر موجود نیست. مایلید در صورت تأمین به شما اطلاع بدهیم؟'
    : 'سلام، ممنون که درباره ' +
      name +
      ' پرسیدید. ' +
      (price ? 'قیمت ثبت‌شده ' + price + ' است. ' : 'برای اعلام قیمت، ابتدا قیمت روز را بررسی می‌کنم. ') +
      question;
  const slides: Slide[] = [
    {
      headline: kind === 'guide' ? name : headline,
      body:
        kind === 'discover'
          ? feature || question
          : kind === 'guide'
            ? detail
            : kind === 'ask'
              ? name + ' · ' + question
              : headline === name
                ? body
                : name,
      cta,
    },
    {
      headline: out ? 'در جست‌وجوی جایگزین؟' : tip,
      body: out
        ? 'ویژگی مدنظرتان را بنویسید تا گزینه‌های دیگر را بررسی کنیم.'
        : kind === 'guide'
          ? question
          : detail,
      cta: out ? 'از نیازتان بگویید' : ask,
    },
    {
      headline: name,
      body: out
        ? 'درخواست پیگیری موجودی'
        : kind === 'ask' || kind === 'discover' || kind === 'guide'
          ? 'نام این مدل را همراه پیام بنویسید.'
          : question,
      cta: out ? cta : 'برای راهنمایی پیام بدهید',
    },
  ];
  return {
    caption,
    reply,
    slides,
    price,
    hashtags: [brand, p.category, name]
      .filter(Boolean)
      .map((s) => '#' + clean(s).replace(/[^\p{L}\p{N}]+/gu, '_'))
      .join(' '),
  };
}
export function calendar(products: Product[], day: string, event: { title: string; date: string } | null) {
  const pool = products.filter((p) => p.stock != null && p.stock > 0);
  const days: Intent[] = ['discover', 'guide', 'ask', 'gift', 'guide', 'discover', 'ask'];
  const index = event ? Math.round((Date.parse(event.date) - Date.parse(day)) / 86400000) : -1;
  if (index >= 0 && index <= 7) days[Math.max(0, index - 1)] = 'event';
  return days.map((intent, i) => ({
    intent,
    day: new Date(Date.parse(day) + i * 86400000).toISOString().slice(0, 10),
    product: pool.length ? pool[i % pool.length] : null,
  }));
}
