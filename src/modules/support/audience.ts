import { KITS } from '../../lib/industry-kits.mjs';
export const groups = {
  prospect: 'مخاطبان بالقوه (بدون نیاز به سابقه)',
  inquiry: 'متقاضیان با درخواست باز',
  New: 'خریداران جدید',
  VIP: 'مشتریان ارزشمند',
  Opportunity: 'فرصت خرید مکمل',
  'At Risk': 'با احتمال قطع خرید',
  Churned: 'غیرفعال',
  repeat: 'خریداران تکراری',
  settled: 'چک‌های دریافتی تسویه‌شده',
  late: 'چک معوق یا برگشتی',
  custom: 'گروه تعریف‌شده در جلسه',
};
export const modes = { one: 'موردی', batch: 'گروهی', period: 'دوره‌ای با شرایط ثابت' };
export const risks = {
  observe: 'مشاهده و بررسی داخلی',
  contact: 'تماس یا پیام',
  price: 'تخفیف یا تغییر قیمت',
  spend: 'هزینه یا تعهد مالی',
};
export const goals = {
  reach: 'جذب مشتری',
  convert: 'تبدیل به خرید',
  retain: 'حفظ مشتری',
  revenue: 'افزایش درآمد',
  profit: 'افزایش سود',
  collect: 'وصول مطالبات',
};
export const sales = {
  normal: 'نقدی',
  credit: 'اقساطی',
  mixed: 'نقدی و اقساطی',
  order: 'سفارشی',
  whole: 'عمده',
};
export const fields = {
  niche: 'زیرصنف و نوع محصول',
  market: 'بازار هدف و سطح قیمت',
  area: 'محدوده جغرافیایی',
  stage: 'مرحله رشد',
  limits: 'منابع و محدودیت‌های اجرا',
  exclude: 'روش‌های ممنوع و استثناها',
};
export type Profile = Record<keyof typeof fields, string> & {
  model: keyof typeof sales;
  industry: string;
  cycle: string;
  channels: string;
  budget: string;
  noDiscount: boolean;
  noContact: boolean;
};
export type Audience = keyof typeof groups;
export type Person = {
  id: string;
  code: string;
  segment: string;
  repeat: boolean;
  inquiry: boolean;
  late: boolean;
  settled: boolean;
  contact: boolean;
  creditBlocked: boolean;
};
export type Plan = {
  group: Audience;
  goal: keyof typeof goals;
  risk: keyof typeof risks;
  mode: keyof typeof modes;
  label: string;
  action: string;
  metric: string;
  reason: string;
  issue: string;
  person: string;
  start: string;
  end: string;
  cost: string;
  message: string;
  cap: number;
  note: string;
  profile: string;
  ids: string[];
  result?: { note: string; cost: string; revenue: string; profit: string; success: string; outcome: string };
};
const trade: Record<string, string> = {
  jewelry: 'وزن، اجرت و مبلغ نهایی دو قطعه متناسب با بودجه را شفاف مقایسه کنید.',
  fashion: 'دو ست متناسب با سایز، سلیقه و فصل را با موجودی واقعی نمایش دهید.',
  salon: 'نمونه‌کار با مجوز و زمان‌های خالی متناسب با خدمت را ارائه کنید.',
  grocery: 'یک سبد پرمصرف محلی را با قیمت روشن و شرایط تحویل معرفی کنید.',
  cafe: 'یک پیشنهاد متناسب با ساعت مراجعه و ظرفیت آشپزخانه را با عکس واقعی غذا معرفی کنید.',
  beauty: 'روش مصرف، ترکیبات و زمان احتمالی اتمام محصول را توضیح دهید.',
};
export function recommend(p: Profile, group: Audience, goal: keyof typeof goals) {
  const sector =
    Object.entries(KITS).find(([, v]) => v.label === p.industry)?.[0] ??
    (/طلا|جواهر|gold/i.test(p.industry)
      ? 'jewelry'
      : /پوشاک|لباس|بوتیک/.test(p.industry)
        ? 'fashion'
        : /آرایشگاه/.test(p.industry)
          ? 'salon'
          : /سوپر|خواربار/.test(p.industry)
            ? 'grocery'
            : /کافه|رستوران/.test(p.industry)
              ? 'cafe'
              : p.industry);
  const item =
    trade[sector] ||
    'نیاز مخاطب را درباره «' +
      (p.niche || KITS[sector]?.categories[0] || 'محصول یا خدمت') +
      '» بپرسید و یک نمونه متناسب معرفی کنید.';
  const credit = ['credit', 'mixed'].includes(p.model);
  const intro = credit ? 'مجموع پرداخت، پیش‌پرداخت و مدارک لازم را پیش از درخواست توضیح دهید. ' : '';
  const approach: Record<Audience, string> = {
    prospect:
      sector === 'jewelry'
        ? 'برای مخاطبان جدید یک نمونه فاکتور شفاف در محل ارائه کنید.'
        : sector === 'fashion'
          ? 'در ویترین یا صفحه فروشگاه، دو استایل را با سایز موجود نشان دهید.'
          : 'در کانال اصلی فروش یک نمونه واقعی برای مخاطبان جدید نمایش دهید.',
    inquiry: 'پرسش بی‌پاسخ و مانع نهایی خرید را مشخص کنید.',
    New: 'تجربه اولین خرید و نیاز به راهنمای استفاده را بررسی کنید.',
    VIP: 'با توجه به خرید قبلی مشاوره اختصاصی بدهید.',
    Opportunity: 'یک مکمل سازگار با خرید قبلی انتخاب کنید.',
    'At Risk': 'علت طولانی شدن فاصله خرید را پیش از پیشنهاد فروش بررسی کنید.',
    Churned: 'دلیل توقف مراجعه را بررسی و تغییر مرتبط فروشگاه را توضیح دهید.',
    repeat: 'از خریداران تکراری درباره معرفی داوطلبانه فروشگاه بازخورد بگیرید.',
    settled: 'پس از بررسی مانده حساب، نیاز جدید را بدون وعده اعتبار بسنجید.',
    late: 'اسناد پرداخت را تطبیق دهید و برنامه وصول را با مسئول مالی مرور کنید. پیشنهاد فروش تازه ندهید.',
    custom: 'فرضیه جلسه را با یک نمونه کوچک از گروه هدف بررسی کنید.',
  };
  const metric = {
    reach: 'تعداد متقاضیان جدید از این مسیر',
    convert: 'نسبت خرید به درخواست واجد شرایط',
    retain: 'نسبت خرید دوباره در چرخه معمول',
    revenue: sector === 'jewelry' ? 'درآمد در کنار وزن و تعداد قطعات فروخته‌شده' : 'درآمد فروش گروه',
    profit: 'سود پس از کسر هزینه اقدام',
    collect: 'مبلغ وصول‌شده از مانده سررسیدشده',
  };
  const focus = {
    reach: 'منبع آشنایی متقاضیان تازه را ثبت کنید.',
    convert: 'دلیل خرید نکردن را در هر درخواست ثبت کنید.',
    retain: 'مانع مراجعه دوباره را با توجه به فاصله معمول خرید بسنجید.',
    revenue: 'مبلغ و تعداد خرید را جداگانه بسنجید.',
    profit: 'هزینه اجرا و سود هر فروش را جدا ثبت کنید.',
    collect: '',
  };
  const internal = p.noContact && group !== 'prospect' && group !== 'custom';
  return {
    action:
      group === 'late'
        ? approach.late
        : internal
          ? 'بدون تماس مستقیم، سابقه «' + groups[group] + '» و موانع خرید را مرور کنید.'
          : approach[group] + ' ' + intro + item + ' ' + focus[goal],
    metric: metric[group === 'late' ? 'collect' : goal],
    reason: [
      KITS[sector]?.label || p.industry,
      p.niche,
      sales[p.model],
      p.market,
      p.area,
      p.stage,
      groups[group],
      goals[goal],
      p.limits,
      p.exclude,
    ]
      .filter(Boolean)
      .join(' · '),
  };
}
export function eligible(people: Person[], group: Audience, risk: keyof typeof risks, credit: boolean) {
  return people.filter((x) => {
    if (risk === 'contact' && !x.contact) return false;
    if (group === 'late') return x.late;
    if (x.late || (credit && x.creditBlocked)) return false;
    return group === 'settled'
      ? x.settled
      : group === 'inquiry'
        ? x.inquiry
        : group === 'repeat'
          ? x.repeat
          : x.segment === group;
  });
}
export function validPlan(b: Plan, p: Profile) {
  if (
    !b.action ||
    !b.metric ||
    !b.person ||
    !b.issue ||
    !b.start ||
    b.end < b.start ||
    !Number.isInteger(b.cap) ||
    b.cap < 1 ||
    b.cap > 500
  )
    return false;
  if (!/^\d{1,12}$/.test(b.cost) || (+b.cost > 0 && p.budget !== '' && +b.cost > +p.budget)) return false;
  if (
    (p.noDiscount && b.risk === 'price') ||
    (p.noContact && b.risk === 'contact') ||
    (b.risk === 'contact' && !b.message)
  )
    return false;
  if (b.group === 'late' && (b.goal !== 'collect' || !['observe', 'contact'].includes(b.risk))) return false;
  if (b.group !== 'late' && b.goal === 'collect') return false;
  if (['custom', 'prospect'].includes(b.group) && (!b.label || b.risk === 'contact')) return false;
  if (
    b.mode === 'period' &&
    (b.risk !== 'observe' ||
      +b.cost > 0 ||
      b.group === 'custom' ||
      b.group === 'prospect' ||
      Date.parse(b.end) - Date.parse(b.start) > 29 * 86400000)
  )
    return false;
  return true;
}
