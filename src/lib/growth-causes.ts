import type { Week } from '../modules/coaching/diagnostic-data';
import { toman } from './explain.mjs';
export type Cause = {
  id: string;
  focus: string;
  title: string;
  support: string;
  against: string;
  test: string;
  href: string;
  path?: string[];
  hold?: string;
  strength: number;
  priority?: number;
  exposure?: number;
  potential?: number;
  control?: number;
  effort?: number;
};
const fa = (v: number) => v.toLocaleString('fa-IR', { maximumFractionDigits: 1 });
const pair = (a: number, b: number) => 'از ' + fa(a) + ' به ' + fa(b);
export function investigate([a, b]: Week[], ready = true) {
  const rows: Cause[] = [];
  const add = (
    id: string,
    focus: string,
    title: string,
    support: string,
    against: string,
    test: string,
    href: string,
    strength: number,
  ) => rows.push({ id, focus, title, support, against, test, href, strength });
  const evidence =
    ready && a && b && [a, b].every((x) => x.recorded && x.orders >= 5 && x.active >= 3 && x.goods > 0);
  if (!evidence) {
    add(
      'data',
      'records',
      'مقایسه دو هفته کامل قابل اتکا نیست',
      'هفته کم‌فروش، ثبت ناقص یا سابقه کوتاه',
      'افت ظاهری می‌تواند از تعطیلی باشد.',
      'دو هفته را با صندوق و روزهای باز تطبیق بده.',
      '/report',
      0,
    );
    return rows;
  }
  const low = a.goods < b.goods,
    fewer = a.orders < b.orders,
    smaller = a.goods / a.orders < b.goods / b.orders;
  const complete = a.priced === a.orders && b.priced === b.orders;
  const unknown = a.orders - a.identified,
    priorMissing = b.orders - b.identified;
  const known = unknown === 0 && priorMissing === 0;
  // Each unidentified invoice can account for at most one more unique buyer.
  const robust = (k: 'returning' | 'fresh') =>
    unknown >= 0 &&
    priorMissing >= 0 &&
    unknown <= a.orders * 0.2 &&
    priorMissing <= b.orders * 0.2 &&
    a[k] + unknown < b[k];
  const bound = (k: 'returning' | 'fresh') =>
    'با احتساب تمام خریدهای بی‌نام، بازه این هفته ' +
    fa(a[k]) +
    ' تا ' +
    fa(a[k] + unknown) +
    ' و هفته قبل ' +
    fa(b[k]) +
    ' تا ' +
    fa(b[k] + priorMissing) +
    ' نفر است. ' +
    (robust(k)
      ? 'حتی در خوش‌بینانه‌ترین حالت افت باقی می‌ماند.'
      : 'برای اولویت دادن به این علت، پوشش هویت یا جدایی بازه‌ها کافی نیست.');
  const costly =
    a.expensive > 0 && a.expensive / Math.max(1, a.requests) > b.expensive / Math.max(1, b.requests);
  const dearer = a.common > 0 && a.matchedPrice > b.matchedPrice;
  const reference = (a.reference ?? []).filter((n) => Number.isFinite(n) && n > 0).sort((x, y) => x - y);
  const mid = reference.length === 4 ? (reference[1] + reference[2]) / 2 : 0;
  const spike = low && mid > 0 && b.goods > mid * 1.3 && a.goods >= mid * 0.9;
  const controls = [
    spike
      ? 'فروش هفته قبل بیش از ۳۰٪ بالاتر از میانه چهار هفته مرجع بوده و فروش اخیر دست‌کم ۹۰٪ میانه است. علت جهش قبلی را بررسی کن.'
      : '',
    a.active < b.active ? 'روزهای فروش کمتر شده. تعطیلی یا ثبت ناقص را رد کن.' : '',
    a.campaigns !== b.campaigns ? 'تعداد کمپین‌های دارای ارسال تغییر کرده. خریدهای مربوط را جدا کن.' : '',
  ].filter(Boolean);
  const reason = controls.join(' ');
  const doubts = [
    !complete || a.missing || b.missing ? 'بهای خرید ناقص است. سود را جدا بررسی کن.' : '',
    !known ? 'خریدهای بی‌نام را جدا کن.' : '',
    dearer ? 'تغییر قیمت اقلام مشابه را کنترل کن.' : '',
  ]
    .filter(Boolean)
    .join(' ');
  if (fewer || a.returning < b.returning || a.fresh < b.fresh) {
    const repeat = a.returning < b.returning;
    add(
      'return',
      'orders',
      'کاهش بازگشت مشتریان',
      'خریدار برگشتی شناسایی‌شده ' + pair(b.returning, a.returning) + '، فاکتور ' + pair(b.orders, a.orders),
      !known
        ? bound('returning')
        : !repeat
          ? 'تعداد مشتریان برگشتی کم نشده است.'
          : a.fresh < b.fresh
            ? 'تعداد مشتریان جدید هم کمتر شده است.'
            : 'فاصله طبیعی بین خریدها ممکن است بیش از یک هفته باشد.',
      'مشتریان سررسیدشده را جدا کن. اگر نرخ بازگشت آنها ثابت است، فرضیه را کنار بگذار.',
      '/customers',
      robust('returning') && repeat ? (fewer ? 2 : 1) : 0,
    );
    add(
      'new',
      'market',
      'کاهش جذب خریدار تازه',
      'خریدار تازه شناسایی‌شده ' + pair(b.fresh, a.fresh),
      !known
        ? bound('fresh')
        : a.fresh >= b.fresh
          ? 'تعداد خریداران تازه کاهش نیافته است.'
          : 'سابقه ناقص ممکن است مشتری قدیمی را تازه نشان دهد.',
      'ورودی و خرید اول را در مسیرهای جذب یکسان بسنج. اگر افت فقط در بازگشتی‌هاست، جذب را تغییر نده.',
      '/acquisition',
      robust('fresh') && a.fresh < b.fresh ? (fewer ? 2 : 1) : 0,
    );
  }
  if (low || a.lost || fewer)
    add(
      'stock',
      'stock',
      'از دست رفتن فروش به دلیل کسری کالا',
      'درخواست همراه با ناموجودی ' +
        pair(b.lost, a.lost) +
        '، ' +
        fa(a.stockDrop) +
        ' قلم از همان کالاها افت تعداد فروش دارند.',
      !a.requests
        ? 'پرس‌وجو ثبت نشده و تقاضای از دست رفته معلوم نیست.'
        : !a.stockDrop
          ? 'هم‌زمانی کسری و افت فروش یک کالا تأیید نشد.'
          : 'کاهش تقاضا نیز می‌تواند فروش را کم کند.',
      'موجودی و درخواست بی‌پاسخ همان قلم را بررسی کن. پس از تأمین محدود، فروش آن را با روز مشابه بسنج.',
      '/inquiries',
      a.stockDrop && complete && low ? 3 : a.lost ? 1 : 0,
    );
  if (low || costly || dearer || a.cheaper) {
    add(
      'price',
      'strategy',
      'فشار قیمت بر فروش',
      a.common
        ? 'قیمت سبد ثابت ' +
            fa(a.common) +
            ' قلم مشترک از ' +
            toman(b.matchedPrice) +
            ' به ' +
            toman(a.matchedPrice) +
            '، اعتراض به قیمت ' +
            pair(b.expensive, a.expensive)
        : 'کالای مشترک کافی نیست. اعتراض به قیمت ' + pair(b.expensive, a.expensive),
      !dearer
        ? 'افزایش قیمت روی اقلام مشترک تأیید نشد.'
        : !costly
          ? 'سهم اعتراض به قیمت افزایش نیافته یا ثبت نشده است.'
          : 'این سبد فقط اقلام مشترک و قیمت پیش از تخفیف را پوشش می‌دهد.',
      'برای اقلام گران‌شده، تعداد فروش و علت انصراف را بررسی کن. اگر تعداد ثابت مانده، اثر قیمت را زیر سؤال ببر.',
      '/pricing',
      dearer && costly && low ? 2 : dearer || costly ? 1 : 0,
    );
    add(
      'competitor',
      'strategy',
      'پیشنهاد ارزان‌تر رقیب',
      fa(a.cheaper) + ' قلم از ' + fa(a.compared) + ' قلم قابل مقایسه، قیمت پایین‌تر نزد رقیب موجود دارند.',
      !a.compared
        ? 'قیمت تازه و قابل مقایسه ثبت نشده است.'
        : !a.cheaper
          ? 'در نمونه قیمت پایین‌تر دیده نشد.'
          : 'قیمت نهایی با هزینه ارسال و شرایط پرداخت می‌تواند متفاوت باشد.',
      'قیمت نهایی یک کالای همسان را استعلام کن و از خریدار منصرف‌شده دلیل انتخابش را بپرس.',
      '/competitors',
      a.cheaper ? (low && costly ? 2 : 1) : 0,
    );
  }
  if (smaller || low) {
    const less = a.units / a.orders < b.units / b.orders;
    add(
      'basket',
      'basket',
      'افت تعداد کالا در فاکتور',
      'تعداد کالا در فاکتور ' + pair(b.units / b.orders, a.units / a.orders),
      !complete
        ? 'جزئیات بعضی فاکتورها ناقص است.'
        : !less
          ? 'تعداد کالا در هر فاکتور کم نشده است.'
          : 'تغییر ترکیب کالا یا بودجه مشتری هم مطرح است.',
      'در یک گروه کالای مشابه، تعداد اقلام و پذیرش پیشنهاد مکمل را بررسی کن.',
      '/basket',
      complete && less ? (smaller ? 2 : 1) : 0,
    );
  }
  if (a.profit < b.profit || a.profit / a.goods < b.profit / b.goods) {
    const discounts = a.discount / a.goods > b.discount / b.goods;
    const costs = complete && !a.missing && !b.missing;
    add(
      'margin',
      'margin',
      'فشار تخفیف بر سود',
      'سود فاکتورها از ' +
        toman(b.profit) +
        ' به ' +
        toman(a.profit) +
        '، سهم تخفیف از مبلغ اولیه (درصد) ' +
        pair((100 * b.discount) / (b.goods + b.discount), (100 * a.discount) / (a.goods + a.discount)),
      !costs
        ? 'بهای برخی اقلام نامشخص است.'
        : !discounts
          ? 'سهم تخفیف بیشتر نشده است. بهای تأمین را هم ببین.'
          : 'تغییر بهای تأمین را از تخفیف جدا کن.',
      'سود اقلام یکسان را با و بدون تخفیف مقایسه کن.',
      '/pricing',
      costs && discounts ? (a.profit / a.goods < b.profit / b.goods ? 2 : 1) : 0,
    );
  }
  if (a.requests || b.requests)
    add(
      'team',
      'team',
      'فرصت‌های پیگیری‌نشده',
      fa(a.pending) + ' درخواست باز بدون پیگیری از ' + fa(a.requests) + ' درخواست هفته اخیر.',
      'درخواست‌های تازه فرصت کمتری برای پیگیری داشته‌اند. این عدد عملکرد فرد را ثابت نمی‌کند.',
      'موارد سررسیدشده را در شیفت‌های مشابه بررسی کن و پاسخ مشتری را ثبت کن.',
      '/inquiries',
      a.pending && low ? 1 : 0,
    );
  if (!rows.length && reason)
    add(
      'data',
      'records',
      'تطبیق دو هفته',
      'شرایط دو هفته متفاوت است.',
      '',
      'روزهای باز و ارسال‌ها را تطبیق بده.',
      '/report',
      1,
    );
  for (const r of rows) {
    if (doubts) r.against += ' ' + doubts;
    if (low && controls.length >= 2) r.hold = reason + ' تا تفکیک این عوامل اقدام تازه پیشنهاد نمی‌شود.';
    if (reason) {
      r.against += ' ' + reason;
      r.strength = Math.min(1, r.strength);
    }
  }
  // Prioritize an investigation, never attribute or add overlapping amounts.
  const ticket = b.goods / b.orders,
    drop = Math.max(0, b.goods - a.goods);
  const margin = complete && !a.missing && !b.missing ? Math.max(0, Math.min(1, b.profit / b.goods)) : null;
  const inputs: Record<string, [number, number, number]> = {
    return: [Math.max(0, b.returning - a.returning - unknown) * ticket, 0.85, 10],
    new: [Math.max(0, b.fresh - a.fresh - unknown) * ticket, 0.55, 15],
    stock: [a.stockValue ?? Math.min(a.stockDrop, a.lost) * ticket, 0.8, 10],
    price: [Math.min(drop, Math.max(0, a.matchedPrice - b.matchedPrice) + ticket * a.expensive), 0.65, 15],
    competitor: [Math.min(drop, ticket * a.cheaper), 0.45, 15],
    basket: [Math.max(0, ticket * a.orders - a.goods), 0.85, 10],
    margin: [Math.max(0, a.discount - (b.discount * a.goods) / b.goods), 0.95, 5],
    team: [a.pending * ticket, 0.9, 5],
  };
  for (const r of rows) {
    const [value, control, effort] = inputs[r.id] ?? [0, 0.5, 10];
    r.exposure = Math.round(Math.max(0, value));
    r.potential =
      r.id === 'margin' ? r.exposure : margin === null ? undefined : Math.round(r.exposure * margin);
    r.effort = effort;
    r.control = control;
    const relative = Math.min(1, (r.exposure + (r.potential ?? 0)) / Math.max(ticket, drop));
    r.priority = r.strength
      ? Math.round(100 * ((0.32 * r.strength) / 3 + 0.5 * relative + 0.12 * control + (0.06 * 5) / effort))
      : 0;
  }
  for (const r of rows) {
    if (!r.strength) continue;
    const upstream: Record<string, string[]> = {
      return: ['stock', 'price', 'competitor', 'team'],
      new: ['competitor', 'price', 'team'],
      basket: ['stock', 'price', 'margin'],
      margin: ['basket', 'price'],
      price: ['competitor', 'stock'],
      stock: ['team'],
      team: ['stock', 'price'],
      competitor: ['price'],
    };
    const alternate = rows
      .filter((v) => v.strength && (upstream[r.id] ?? []).includes(v.id))
      .sort((x, y) => (y.priority ?? 0) - (x.priority ?? 0));
    const gate =
      reason ||
      (mid
        ? 'فروش اخیر را با میانه چهار هفته مرجع، ' + toman(Math.round(mid)) + '، و روزهای باز تطبیق بده.'
        : 'قبل از اقدام، روزهای باز و ثبت کامل را تأیید کن. چهار هفته مرجع کامل در دسترس نیست.');
    r.path = [
      gate,
      alternate.length
        ? 'توضیح رقیب · ' + alternate.map((v) => v.title + '. ' + v.test).join(' ')
        : 'برای سنجش توضیح رقیب، یک گروه مشابه بدون این تغییر پیدا کن.',
      r.test,
      'فقط یک عامل را تغییر بده. اگر اختلاف در گروه مشابه هم دیده شد، این فرضیه را بازبینی کن.',
    ];
  }
  return rows.sort(
    (a, b) =>
      Number(b.strength >= 2) - Number(a.strength >= 2) ||
      (b.priority ?? 0) - (a.priority ?? 0) ||
      b.strength - a.strength,
  );
}

// Symmetric decomposition avoids assigning the interaction to either driver.
export function drivers([a, b]: Week[]) {
  if (!a?.recorded || !b?.recorded || Math.min(a.orders, b.orders) < 5 || Math.min(a.active, b.active) < 3)
    return [];
  const delta = a.goods - b.goods;
  const count = Math.round(((a.orders - b.orders) * (a.goods / a.orders + b.goods / b.orders)) / 2);
  const parts = [
    { name: 'تعداد فاکتور', amount: count },
    { name: 'مبلغ متوسط هر فاکتور', amount: delta - count },
  ];
  const decline = parts.reduce((s, v) => s + Math.max(0, -v.amount), 0);
  return parts
    .sort((u, v) => u.amount - v.amount)
    .map((r) => ({ ...r, share: decline ? Math.round((100 * Math.max(0, -r.amount)) / decline) : 0 }));
}
