import { guideFor, industryKey } from './industry-guides.ts';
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
  guidance?: { probe: string; measure: string; guard: string } | null;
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
export function recommend(p: Profile, group: Audience, goal: keyof typeof goals) {
  const sector = industryKey(p.industry);
  const guide = guideFor(sector);
  const fallback =
    'نیاز مخاطب را درباره «' +
    (p.niche || KITS[sector]?.categories[0] || 'محصول یا خدمت') +
    '» بپرسید و یک نمونه متناسب معرفی کنید.';
  const item = guide
    ? {
        prospect: guide.discover,
        inquiry: guide.compare,
        New: guide.first,
        VIP: guide.care,
        Opportunity: guide.extra,
        'At Risk': guide.returning,
        Churned: guide.returning,
        repeat: guide.care,
        settled: guide.compare,
        late: '',
        custom: guide.probe,
      }[group]
    : fallback;
  const credit = ['credit', 'mixed'].includes(p.model);
  const intro =
    credit && ['prospect', 'inquiry', 'settled'].includes(group)
      ? 'مجموع پرداخت، پیش‌پرداخت و مدارک لازم را پیش از درخواست توضیح دهید. '
      : p.model === 'whole'
        ? 'حداقل سفارش و زمان تأمین را کنترل کنید. '
        : p.model === 'order'
          ? 'ظرفیت ساخت و زمان تحویل را کنترل کنید. '
          : '';
  const approach: Record<Audience, string> = {
    prospect: p.channels?.includes('social')
      ? 'برای معرفی عمومی در صفحه فروشگاه، محتوای زیر را آماده کنید.'
      : p.channels?.includes('website')
        ? 'در صفحه محصول، این معرفی را آزمایش کنید.'
        : 'برای مراجعه اول، این روش را آزمایش کنید.',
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
  const value = group === 'late' ? 'collect' : goal;
  const internal = p.noContact && group !== 'prospect' && group !== 'custom';
  return {
    action:
      group === 'late'
        ? approach.late
        : internal
          ? 'بدون تماس مستقیم، سابقه «' +
            groups[group] +
            '» و موانع خرید را مرور کنید. ' +
            (guide?.probe ?? '')
          : approach[group] + ' ' + intro + item + ' ' + focus[value],
    metric: metric[value],
    guidance:
      group === 'late' ? null : guide && { probe: guide.probe, measure: guide.measure, guard: guide.guard },
    reason: [
      KITS[sector]?.label || p.industry,
      p.niche,
      sales[p.model],
      p.market,
      p.area,
      p.stage,
      groups[group],
      goals[value],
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
