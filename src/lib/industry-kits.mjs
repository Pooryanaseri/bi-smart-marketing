// What each kind of store gets (migration 0157 holds its database side: thresholds, default cycle, wording):
// the answers the signup fills in for it, the tools it sees first, the words its menu uses, the product categories it
// is offered, and three first steps. Nothing is removed for any kind: tools it rarely needs fold into «پیشرفته».
// Pure data and functions, shared by the pages and tests/industry-kits.test.mjs.

/**
 * @typedef {{ label: string, icon: string, hint: string, group: string, cycle: string, inventory: boolean, seasonal: boolean,
 *   customerType: 'consumer' | 'business' | 'both', channels: string[],
 *   items?: string, customers?: string, featured: string[], fold?: string[], categories: string[],
 *   tips: { text: string, href: string }[], note?: string }} Kit
 */

/** groups, in the order the signup lists them */
export const INDUSTRY_GROUPS = ['مد و زیبایی', 'خوراک و نوشیدنی', 'سلامت و حیوانات', 'خانه، دیجیتال و فنی', 'فرهنگ، ورزش و هدیه', 'عمده و سایر'];

/** @type {Record<string, Kit>} */
export const KITS = {
  fashion: {
    label: 'مد و پوشاک', icon: '👗', hint: 'لباس، کیف و کفش', group: 'مد و زیبایی', cycle: 'quarterly', inventory: true, seasonal: true, customerType: 'consumer', channels: ['in_store', 'social'],
    featured: ['/pricing', '/content', '/gifts', '/basket'],
    categories: ['مانتو', 'شلوار', 'پیراهن و بلوز', 'کیف', 'کفش', 'اکسسوری'],
    tips: [
      { text: 'کالای راکد آخر فصل را با حراج سودآور خالی کنید', href: '/pricing' },
      { text: 'پیشنهاد ست‌کردن (شلوار با پیراهن) از سبد خرید مشتری‌ها', href: '/basket' },
      { text: 'محتوای هفته برای اینستاگرام از کالاهای پرفروش', href: '/content' },
    ],
  },
  kids: {
    label: 'دنیای کودک', icon: '🧸', hint: 'سیسمونی، اسباب‌بازی و پوشاک کودک', group: 'مد و زیبایی', cycle: 'quarterly', inventory: true, seasonal: true, customerType: 'consumer', channels: ['in_store', 'social'],
    featured: ['/calendar', '/gifts', '/basket', '/preorders'],
    categories: ['سیسمونی', 'لباس نوزاد', 'لباس کودک', 'اسباب‌بازی', 'کالسکه و صندلی', 'بهداشت کودک'],
    tips: [
      { text: 'مناسبت‌ها (روز کودک، شب یلدا، شروع مدرسه) را از حالا برنامه‌ریزی کنید', href: '/calendar' },
      { text: 'بسته‌های سیسمونی از کالاهایی که با هم خریده می‌شوند', href: '/basket' },
      { text: 'هدیه و استوری برای خریدهای کادویی', href: '/gifts' },
    ],
  },
  jewelry: {
    label: 'طلا و جواهر', icon: '💍', hint: 'جواهر، نقره و بدلیجات', group: 'مد و زیبایی', cycle: 'yearly', inventory: true, seasonal: true, customerType: 'consumer', channels: ['in_store', 'social'],
    featured: ['/calendar', '/preorders', '/gifts', '/inquiries'], fold: ['/basket', '/carts'],
    categories: ['انگشتر', 'گردنبند', 'دستبند', 'گوشواره', 'سرویس', 'سکه و شمش'],
    tips: [
      { text: 'مناسبت‌های هدیه (ولنتاین ایرانی، روز زن، سالگرد) را در تقویم ببینید', href: '/calendar' },
      { text: 'سفارش ساخت و پیش‌فروش را ثبت و پیگیری کنید', href: '/preorders' },
      { text: 'استعلام‌های قیمت را بی‌جواب نگذارید', href: '/inquiries' },
    ],
  },
  optical: {
    label: 'عینک و ساعت', icon: '👓', hint: 'عینک طبی و آفتابی، لنز و ساعت', group: 'مد و زیبایی', cycle: 'yearly', inventory: true, seasonal: false, customerType: 'consumer', channels: ['in_store'],
    featured: ['/replenishment', '/inquiries', '/calendar'],
    categories: ['عینک طبی', 'عینک آفتابی', 'لنز', 'ساعت', 'لوازم جانبی'],
    tips: [
      { text: 'یادآوری تعویض لنز و معاینه سالانه به مشتری‌های قبلی', href: '/replenishment' },
      { text: 'استعلام‌های قیمت و موجودی را بی‌جواب نگذارید', href: '/inquiries' },
      { text: 'فصل آفتاب و شروع مدرسه را در تقویم برنامه‌ریزی کنید', href: '/calendar' },
    ],
  },
  beauty: {
    label: 'آرایش و مراقبت', icon: '💄', hint: 'آرایشی، بهداشتی و عطر', group: 'مد و زیبایی', cycle: 'monthly', inventory: true, seasonal: false, customerType: 'consumer', channels: ['in_store', 'social'],
    featured: ['/replenishment', '/basket', '/content', '/gifts'],
    categories: ['مراقبت پوست', 'آرایش صورت', 'مراقبت مو', 'عطر و ادکلن', 'بهداشتی'],
    tips: [
      { text: 'یادآوری خرید دوباره وقتی کرم یا شامپوی مشتری تمام می‌شود', href: '/replenishment' },
      { text: 'بسته‌های مراقبتی از کالاهایی که با هم خریده می‌شوند', href: '/basket' },
      { text: 'محتوای هفته برای اینستاگرام', href: '/content' },
    ],
  },
  salon: {
    label: 'سالن زیبایی', icon: '💇', hint: 'آرایشگاه و خدمات زیبایی', group: 'مد و زیبایی', cycle: 'monthly', inventory: false, seasonal: false, customerType: 'consumer', channels: ['in_store', 'social', 'phone'],
    items: 'خدمات', featured: ['/replenishment', '/hours', '/gifts', '/acquisition'], fold: ['/competitors', '/wholesale', '/carts', '/basket'],
    categories: ['کوتاهی و براشینگ', 'رنگ و مش', 'ناخن', 'پوست و اصلاح', 'میکاپ'],
    tips: [
      { text: 'یادآوری نوبت بعدی به مشتری‌هایی که وقتشان رسیده', href: '/replenishment' },
      { text: 'ساعت‌های خلوت را ببینید و نوبت‌ها را پخش کنید', href: '/hours' },
      { text: 'مشتری تازه از معرفی مشتری‌های راضی', href: '/acquisition' },
    ],
  },
  grocery: {
    label: 'سوپرمارکت', icon: '🛒', hint: 'مواد غذایی و خواربار', group: 'خوراک و نوشیدنی', cycle: 'weekly', inventory: true, seasonal: false, customerType: 'consumer', channels: ['in_store', 'phone'],
    featured: ['/replenishment', '/hours', '/basket', '/pricing'],
    categories: ['لبنیات', 'نان و غلات', 'کنسرو و غذای آماده', 'نوشیدنی', 'تنقلات', 'شوینده'],
    tips: [
      { text: 'هشدار پیش از تمام شدن کالاهای پرفروش (در صفحه کالاها)', href: '/products' },
      { text: 'ساعت‌های شلوغ را ببینید و نیرو را بچینید', href: '/hours' },
      { text: 'یادآوری خرید هفتگی به مشتری‌های همیشگی', href: '/replenishment' },
    ],
  },
  fresh: {
    label: 'تازه‌ها', icon: '🥬', hint: 'میوه، تره‌بار و پروتئین', group: 'خوراک و نوشیدنی', cycle: 'weekly', inventory: true, seasonal: true, customerType: 'consumer', channels: ['in_store', 'phone'],
    featured: ['/hours', '/pricing', '/replenishment'], fold: ['/competitors', '/carts'],
    categories: ['میوه', 'سبزی و صیفی', 'گوشت قرمز', 'مرغ', 'ماهی', 'تخم‌مرغ'],
    tips: [
      { text: 'کالای مانده را پیش از خراب شدن با قیمت سودآور بفروشید', href: '/pricing' },
      { text: 'ساعت‌های شلوغ را ببینید تا بار تازه را به‌موقع بچینید', href: '/hours' },
      { text: 'یادآوری خرید هفتگی به مشتری‌های تلفنی', href: '/replenishment' },
    ],
  },
  confectionery: {
    label: 'شیرینی و آجیل', icon: '🍰', hint: 'شیرینی، آجیل، خشکبار و شکلات', group: 'خوراک و نوشیدنی', cycle: 'monthly', inventory: true, seasonal: true, customerType: 'consumer', channels: ['in_store', 'phone', 'social'],
    featured: ['/calendar', '/preorders', '/hours', '/gifts'], fold: ['/competitors'],
    categories: ['شیرینی تر', 'شیرینی خشک', 'کیک', 'آجیل', 'خشکبار', 'شکلات'],
    tips: [
      { text: 'نوروز و یلدا را زودتر از همه برنامه‌ریزی کنید', href: '/calendar' },
      { text: 'سفارش‌های پیش از مناسبت را با پیش‌فروش ثبت کنید', href: '/preorders' },
      { text: 'بسته‌های هدیه برای مناسبت‌ها', href: '/gifts' },
    ],
  },
  cafe: {
    label: 'کافه و رستوران', icon: '☕', hint: 'کافه، رستوران و فست‌فود', group: 'خوراک و نوشیدنی', cycle: 'weekly', inventory: true, seasonal: false, customerType: 'consumer', channels: ['in_store', 'phone', 'social'],
    items: 'منو', customers: 'مهمانان', featured: ['/hours', '/content', '/gifts', '/acquisition'], fold: ['/competitors', '/wholesale', '/carts'],
    categories: ['نوشیدنی گرم', 'نوشیدنی سرد', 'دسر و کیک', 'صبحانه', 'غذای اصلی', 'پیش‌غذا'],
    tips: [
      { text: 'ساعت‌های خلوت را با پیشنهاد مناسب پر کنید', href: '/hours' },
      { text: 'آیتم‌هایی که با هم سفارش داده می‌شوند (منوی ترکیبی)', href: '/basket' },
      { text: 'مهمان تازه از معرفی مهمانان همیشگی', href: '/acquisition' },
    ],
  },
  pharmacy: {
    label: 'داروخانه', icon: '💊', hint: 'دارو، مکمل و تجهیزات پزشکی', group: 'سلامت و حیوانات', cycle: 'monthly', inventory: true, seasonal: false, customerType: 'consumer', channels: ['in_store', 'phone'],
    items: 'اقلام', featured: ['/replenishment', '/hours', '/inquiries'], fold: ['/gifts', '/content', '/competitors', '/carts'],
    categories: ['دارو', 'مکمل و ویتامین', 'آرایشی و بهداشتی', 'تجهیزات پزشکی', 'مادر و کودک'],
    tips: [
      { text: 'یادآوری تهیه دوباره اقلام همیشگی (پیام هیچ‌وقت نام دارو را نمی‌برد)', href: '/replenishment' },
      { text: 'هشدار پیش از تمام شدن اقلام پرمصرف (در صفحه کالاها)', href: '/products' },
      { text: 'ساعت‌های شلوغ را ببینید و نیرو را بچینید', href: '/hours' },
    ],
    note: 'برای دارو پیام تبلیغاتی و تخفیف نفرستید؛ کمپین را فقط برای آرایشی، بهداشتی و مکمل به کار ببرید.',
  },
  pet: {
    label: 'پت‌شاپ', icon: '🐾', hint: 'غذا و لوازم حیوانات خانگی', group: 'سلامت و حیوانات', cycle: 'monthly', inventory: true, seasonal: false, customerType: 'consumer', channels: ['in_store', 'social', 'phone'],
    featured: ['/replenishment', '/basket', '/content'],
    categories: ['غذای سگ', 'غذای گربه', 'تشویقی', 'خاک و بهداشت', 'لوازم و اسباب‌بازی'],
    tips: [
      { text: 'یادآوری خرید دوباره غذا وقتی بسته قبلی تمام می‌شود', href: '/replenishment' },
      { text: 'بسته‌های غذا و تشویقی از سبد خرید مشتری‌ها', href: '/basket' },
      { text: 'محتوای هفته برای اینستاگرام', href: '/content' },
    ],
  },
  electronics: {
    label: 'دیجیتال', icon: '💻', hint: 'لپ‌تاپ، صوتی و لوازم الکترونیکی', group: 'خانه، دیجیتال و فنی', cycle: 'yearly', inventory: true, seasonal: false, customerType: 'consumer', channels: ['in_store', 'website', 'social'],
    featured: ['/competitors', '/inquiries', '/returns', '/pricing'],
    categories: ['لپ‌تاپ', 'تبلت', 'هدفون و اسپیکر', 'لوازم جانبی', 'قطعات'],
    tips: [
      { text: 'قیمت رقبا را برای کالاهای پرفروش زیر نظر بگیرید', href: '/competitors' },
      { text: 'استعلام‌های قیمت و موجودی را بی‌جواب نگذارید', href: '/inquiries' },
      { text: 'علت مرجوعی‌ها را ببینید تا تکرار نشوند', href: '/returns' },
    ],
  },
  mobile: {
    label: 'موبایل', icon: '📱', hint: 'گوشی و لوازم جانبی', group: 'خانه، دیجیتال و فنی', cycle: 'half_yearly', inventory: true, seasonal: false, customerType: 'consumer', channels: ['in_store', 'social'],
    featured: ['/competitors', '/basket', '/inquiries', '/returns'],
    categories: ['گوشی', 'قاب و محافظ', 'شارژر و کابل', 'هندزفری', 'پاوربانک'],
    tips: [
      { text: 'لوازم جانبی که همراه گوشی خریده می‌شوند را پیشنهاد دهید', href: '/basket' },
      { text: 'قیمت رقبا را برای گوشی‌های پرفروش زیر نظر بگیرید', href: '/competitors' },
      { text: 'استعلام‌های قیمت را بی‌جواب نگذارید', href: '/inquiries' },
    ],
  },
  home: {
    label: 'خانه و آشپزخانه', icon: '🍳', hint: 'لوازم خانگی، ظروف و دکوری', group: 'خانه، دیجیتال و فنی', cycle: 'yearly', inventory: true, seasonal: true, customerType: 'consumer', channels: ['in_store', 'social'],
    featured: ['/inquiries', '/calendar', '/basket', '/returns'],
    categories: ['لوازم برقی', 'ظروف', 'لوازم آشپزخانه', 'دکوری', 'شستشو و نظافت'],
    tips: [
      { text: 'فصل جهیزیه و مناسبت‌ها را در تقویم برنامه‌ریزی کنید', href: '/calendar' },
      { text: 'کالاهایی که با هم خریده می‌شوند (سرویس و ست)', href: '/basket' },
      { text: 'استعلام‌های قیمت را بی‌جواب نگذارید', href: '/inquiries' },
    ],
  },
  furniture: {
    label: 'مبل و دکوراسیون', icon: '🛋️', hint: 'مبلمان، فرش و پرده', group: 'خانه، دیجیتال و فنی', cycle: 'yearly', inventory: true, seasonal: true, customerType: 'consumer', channels: ['in_store', 'social', 'phone'],
    featured: ['/inquiries', '/preorders', '/calendar'], fold: ['/replenishment', '/basket'],
    categories: ['مبل', 'میز و صندلی', 'تخت و کمد', 'فرش', 'پرده', 'دکوری'],
    tips: [
      { text: 'سفارش ساخت و پیش‌فروش را ثبت و پیگیری کنید', href: '/preorders' },
      { text: 'استعلام‌های قیمت را بی‌جواب نگذارید', href: '/inquiries' },
      { text: 'فصل جهیزیه و نوروز را در تقویم برنامه‌ریزی کنید', href: '/calendar' },
    ],
  },
  building: {
    label: 'ابزار و ساختمان', icon: '🛠️', hint: 'ابزار، یراق و مصالح', group: 'خانه، دیجیتال و فنی', cycle: 'quarterly', inventory: true, seasonal: false, customerType: 'both', channels: ['in_store', 'phone', 'wholesale'],
    featured: ['/wholesale', '/inquiries', '/replenishment'], fold: ['/gifts', '/content', '/carts'],
    categories: ['ابزار دستی', 'ابزار برقی', 'یراق‌آلات', 'شیرآلات و لوله', 'برق ساختمان', 'رنگ'],
    tips: [
      { text: 'قیمت پله‌ای برای خرید عمده پیمانکارها', href: '/wholesale' },
      { text: 'استعلام‌های قیمت را بی‌جواب نگذارید', href: '/inquiries' },
      { text: 'یادآوری خرید دوباره به مشتری‌های همیشگی', href: '/replenishment' },
    ],
  },
  auto: {
    label: 'خودرو', icon: '🚗', hint: 'لوازم یدکی و خدمات خودرو', group: 'خانه، دیجیتال و فنی', cycle: 'half_yearly', inventory: true, seasonal: false, customerType: 'both', channels: ['in_store', 'phone'],
    featured: ['/replenishment', '/inquiries', '/wholesale'], fold: ['/gifts', '/content', '/carts'],
    categories: ['روغن و فیلتر', 'لنت و ترمز', 'باتری', 'لاستیک', 'قطعات موتور', 'لوازم جانبی'],
    tips: [
      { text: 'یادآوری تعویض روغن و سرویس دوره‌ای', href: '/replenishment' },
      { text: 'استعلام‌های قطعه را بی‌جواب نگذارید', href: '/inquiries' },
      { text: 'قیمت عمده برای تعمیرگاه‌های همکار', href: '/wholesale' },
    ],
  },
  books: {
    label: 'کتاب و نوشت‌افزار', icon: '📚', hint: 'کتاب، لوازم‌التحریر و لوازم هنری', group: 'فرهنگ، ورزش و هدیه', cycle: 'quarterly', inventory: true, seasonal: true, customerType: 'consumer', channels: ['in_store', 'social'],
    featured: ['/calendar', '/preorders', '/content', '/basket'],
    categories: ['کتاب', 'کمک‌آموزشی', 'دفتر و کاغذ', 'نوشت‌افزار', 'لوازم هنری'],
    tips: [
      { text: 'شروع مدرسه و نمایشگاه کتاب را در تقویم برنامه‌ریزی کنید', href: '/calendar' },
      { text: 'پیش‌فروش کتاب‌های تازه', href: '/preorders' },
      { text: 'بسته‌های بازگشایی مدرسه از سبد خرید مشتری‌ها', href: '/basket' },
    ],
  },
  sports: {
    label: 'ورزش و طبیعت‌گردی', icon: '⛰️', hint: 'لوازم ورزشی، کوهنوردی و کمپینگ', group: 'فرهنگ، ورزش و هدیه', cycle: 'half_yearly', inventory: true, seasonal: true, customerType: 'consumer', channels: ['in_store', 'social'],
    featured: ['/calendar', '/content', '/basket'],
    categories: ['پوشاک ورزشی', 'کفش ورزشی', 'کوهنوردی و کمپینگ', 'بدنسازی', 'توپ و راکت'],
    tips: [
      { text: 'فصل کوه و باشگاه را در تقویم برنامه‌ریزی کنید', href: '/calendar' },
      { text: 'کالاهایی که با هم خریده می‌شوند (کفش با جوراب)', href: '/basket' },
      { text: 'محتوای هفته برای اینستاگرام', href: '/content' },
    ],
  },
  flowers: {
    label: 'گل و گیاه', icon: '💐', hint: 'دسته‌گل، گلدان و گل مراسم', group: 'فرهنگ، ورزش و هدیه', cycle: 'monthly', inventory: true, seasonal: true, customerType: 'consumer', channels: ['in_store', 'social', 'phone'],
    featured: ['/calendar', '/preorders', '/hours', '/gifts'], fold: ['/competitors', '/carts'],
    categories: ['دسته گل', 'سبد و باکس گل', 'گلدان آپارتمانی', 'گل مراسم', 'کود و لوازم'],
    tips: [
      { text: 'روز زن، روز مادر و ولنتاین را زودتر برنامه‌ریزی کنید', href: '/calendar' },
      { text: 'سفارش‌های مراسم را با پیش‌فروش ثبت کنید', href: '/preorders' },
      { text: 'ساعت‌های شلوغ را ببینید تا گل تازه به‌موقع برسد', href: '/hours' },
    ],
  },
  handicraft: {
    label: 'صنایع دستی و سوغات', icon: '🏺', hint: 'هنر دست ایرانی و سوغات', group: 'فرهنگ، ورزش و هدیه', cycle: 'yearly', inventory: true, seasonal: true, customerType: 'consumer', channels: ['in_store', 'social'],
    featured: ['/tourist', '/content', '/gifts'],
    categories: ['سفال و سرامیک', 'فرش و گلیم', 'مس و فلز', 'چوب', 'سوغات خوراکی', 'زیورآلات دست‌ساز'],
    tips: [
      { text: 'فصل گردشگری را ببینید و کالا را به‌موقع آماده کنید', href: '/tourist' },
      { text: 'محتوای هفته برای اینستاگرام از کارهای دست‌ساز', href: '/content' },
      { text: 'هدیه و استوری برای خریدهای کادویی', href: '/gifts' },
    ],
  },
  wholesale: {
    label: 'عمده و پخش', icon: '📦', hint: 'فروش به همکاران و فروشگاه‌ها', group: 'عمده و سایر', cycle: 'monthly', inventory: true, seasonal: false, customerType: 'business', channels: ['wholesale', 'phone'],
    customers: 'همکاران', featured: ['/wholesale', '/inquiries', '/replenishment', '/acquisition'], fold: ['/competitors', '/gifts', '/carts'],
    categories: [],
    tips: [
      { text: 'قیمت پله‌ای برای خرید بیشتر همکاران', href: '/wholesale' },
      { text: 'یادآوری سفارش دوباره به همکاران همیشگی', href: '/replenishment' },
      { text: 'استعلام‌های قیمت را بی‌جواب نگذارید', href: '/inquiries' },
    ],
  },
  other: {
    label: 'سایر کسب‌وکارها', icon: '✨', hint: 'اگر صنفتان در فهرست نیست', group: 'عمده و سایر', cycle: 'quarterly', inventory: true, seasonal: false, customerType: 'consumer', channels: ['in_store'],
    featured: [], categories: [],
    tips: [
      { text: 'کالاها را اضافه کنید تا هشدار موجودی و کالای راکد کار کند', href: '/products' },
      { text: 'هر فروش را از «ثبت فروش» ثبت کنید', href: '/sell' },
      { text: 'هدف سود ماه را مشخص کنید', href: '/goal' },
    ],
  },
};

/** @param {string | null | undefined} key */
export const kitOf = (key) => (key && KITS[key]) || null;

/** The kinds grouped for a select (optgroups), in INDUSTRY_GROUPS order. */
export function industryOptions() {
  return INDUSTRY_GROUPS.map((group) => ({
    group, options: Object.entries(KITS).filter(([, k]) => k.group === group).map(([value, k]) => ({ value, label: k.label, icon: k.icon, hint: k.hint })),
  }));
}

/** The menu's words for this kind: «کالاها» and «مشتریان» unless the kind names them otherwise. */
/** @param {string | null | undefined} key */
export function vocabOf(key) {
  const k = kitOf(key);
  return { items: k?.items ?? 'کالاها', customers: k?.customers ?? 'مشتریان' };
}

/**
 * The business profile a new store starts with when its owner picked a kind at signup (apply_business_profile).
 * @param {string} key
 */
export function starterProfile(key) {
  const k = kitOf(key);
  if (!k) return null;
  return {
    industry_key: key, purchase_cycle: k.cycle, sales_channels: k.channels, customer_type: k.customerType,
    has_inventory: k.inventory, seasonal: k.seasonal, avg_ticket: null,
  };
}

/** Categories offered when adding a product: the kind's usual ones the store does not have yet. */
/** @param {string | null | undefined} key @param {string[]} existing */
export function suggestedCategories(key, existing) {
  const have = new Set(existing.map((c) => c.trim()));
  return (kitOf(key)?.categories ?? []).filter((c) => !have.has(c));
}
