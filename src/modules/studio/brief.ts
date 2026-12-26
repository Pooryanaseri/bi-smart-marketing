import { amount, clean, type Product, type Medium, type Slide } from './copy.ts';

export const strategies = {
  compare: ['قیمت و ارزش', 'مقایسه دو گزینه با قیمت روشن', 'درخواست مقایسه و خرید اول', 'compare'],
  substitute: [
    'جایگزین موجود',
    'یک مدل موجود با کاربرد مشابه معرفی کن',
    'استعلام برای کالای موجود',
    'budget',
  ],
  friction: ['تکمیل درخواست', 'مراحل تماس را قبل از فرم توضیح بده', 'درخواست ثبت‌شده از شروع فرم', 'budget'],
  attention: ['جلب توجه', 'سؤال واقعی خرید را در عنوان امتحان کن', 'شروع فرم از بازدید', 'gift'],
  trust: ['رفع تردید', 'به یک سؤال خرید با اطلاعات قابل بررسی جواب بده', 'خرید اول از درخواست', 'compare'],
  explore: [
    'شناخت تقاضا',
    'با یک راهنمای انتخاب رایگان مخاطب پیدا کن',
    'درخواست جدید با منبع مشخص',
    'budget',
  ],
} as const;
export type Issue = keyof typeof strategies;
export type Signal = {
  people: number;
  buyers: number;
  price: number;
  stock: number;
  views: number;
  forms: number;
  sent: number;
};
const fa = (n: number) => n.toLocaleString('fa-IR');
export function diagnose(s: Signal) {
  const lost = s.people - s.buyers;
  function find(issue: Issue, reason: string) {
    return { issue, reason };
  }
  if (lost >= 5 && Math.max(s.price, s.stock) >= 3 && Math.max(s.price, s.stock) / lost >= 0.35) {
    const stock = s.stock >= s.price;
    return find(
      stock ? 'substitute' : 'compare',
      fa(stock ? s.stock : s.price) +
        ' نفر از ' +
        fa(lost) +
        ' متقاضی بدون خرید، با مانع ' +
        (stock ? 'موجودی' : 'قیمت') +
        ' روبه‌رو شدند.',
    );
  }
  if (s.forms >= 15 && s.sent / s.forms < 0.5)
    return find('friction', 'از ' + fa(s.forms) + ' شروع فرم فقط ' + fa(s.sent) + ' درخواست تازه ثبت شد.');
  if (s.views >= 30 && s.forms / s.views < 0.2)
    return find('attention', 'از ' + fa(s.views) + ' بازدید فقط ' + fa(s.forms) + ' نفر فرم را شروع کردند.');
  if (s.people >= 15 && s.buyers / s.people < 0.2)
    return find(
      'trust',
      'از ' +
        fa(s.people) +
        ' متقاضی دارای هفت روز فرصت خرید، ' +
        fa(s.buyers) +
        ' نفر خرید کردند. علت را با پرسش بسنج.',
    );
  return find('explore', 'مانع غالبی پیدا نشد. ابتدا یک مسیر کم‌هزینه را جداگانه بسنج.');
}
export function draft(
  issue: Issue,
  p: Product,
  products: Product[],
  medium: Medium,
  feature: string,
  second = false,
) {
  if (!p.id || !p.stock || p.stock <= 0 || !(p.price > 0)) return null;
  const name = clean(p.name),
    price = amount(p.price),
    facts = clean(feature).slice(0, 70);
  const other = products
    .filter(
      (x) =>
        x.id !== p.id &&
        p.category &&
        x.category === p.category &&
        Number(x.stock) > 0 &&
        x.price > 0 &&
        x.price < p.price,
    )
    .sort((a, b) => b.price - a.price)[0];
  const pair = issue === 'compare' && other;
  const query = /طلا|النگو|انگشتر|گردنبند|دستبند|پلاک|جواهر/.test(name + p.category)
    ? 'وزن، اجرت و مبلغ نهایی'
    : /لباس|کفش|پوشاک|مانتو/.test(name + p.category)
      ? 'اندازه، جنس و شرایط تعویض'
      : 'کاربرد، مشخصات و مبلغ نهایی';
  const ideas: Record<Issue, [string, string, string, string]> = {
    compare: [
      'با چه بودجه‌ای انتخاب کنیم؟',
      'فرق دو انتخاب کجاست؟',
      pair
        ? 'برای مقایسه، ' +
          clean(pair.name) +
          ' با قیمت ' +
          amount(pair.price) +
          ' رو هم ببین. اختلاف قیمت دو مدل ' +
          amount(p.price - pair.price) +
          ' است.'
        : 'قبل از تصمیم، ' + query + ' رو بپرس.',
      'حدود بودجه‌ت رو بگو',
    ],
    substitute: [
      'هنوز دنبال مدل مناسب می‌گردی؟',
      'جایگزین رو چطور انتخاب کنیم؟',
      'بگو کدوم ویژگی برات مهمه تا ببینیم این مدل به کارت میاد یا نه.',
      'ویژگی موردنظرت رو بگو',
    ],
    friction: [
      'اول ببین، بعد تصمیم بگیر',
      'بعد از ثبت درخواست چی می‌شه؟',
      'مدل رو انتخاب کن و شماره‌ت رو برای پیگیری همون درخواست بذار. اجازه پیام تبلیغاتی اختیاریه.',
      'مدل رو انتخاب کن',
    ],
    attention: [
      'برای کی هدیه می‌گیری؟',
      'با بودجه‌ت چی می‌شه انتخاب کرد؟',
      'از سلیقه کسی که براش هدیه می‌گیری بگو. با هم گزینه‌ها رو مقایسه کنیم.',
      'یه راهنمایی بگیر',
    ],
    trust: [
      'قبل از خرید چی بپرسیم؟',
      'کجای انتخاب هنوز مبهمه؟',
      'برای این مدل درباره ' + query + ' سؤال کن و بعد تصمیم بگیر.',
      'سؤالت رو بنویس',
    ],
    explore: [
      'از کجا انتخاب رو شروع کنیم؟',
      'قیمت مهم‌تره یا کاربرد؟',
      'بگو برای چه کاری می‌خوای و چقدر می‌خوای هزینه کنی تا با هم مقایسه کنیم.',
      'بودجه‌ت رو مشخص کن',
    ],
  };
  const [a, b, body, cta] = ideas[issue],
    title = second ? b : a;
  const line = name + ' · ' + price;
  const slides: Slide[] = [
    { headline: title, body: line, cta },
    { headline: name.slice(0, 42), body: facts || body, cta: 'جزئیات رو بررسی کن' },
    { headline: 'انتخاب با توئه', body: facts ? body : line, cta },
  ];
  const caption =
    medium === 'sms'
      ? [title, line, cta].join(' ')
      : [title, line, facts, body, cta].filter(Boolean).join('\n');
  return { caption, slides, title, alternate: second ? a : b, body, cta, pair: pair ? pair.id : null };
}
