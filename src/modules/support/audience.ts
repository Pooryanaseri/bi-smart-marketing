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
  sources?: string;
  barriers?: string;
  need?: string;
  advantage?: string;
  advance?: string;
  terms?: string;
  security?: string;
  speed?: string;
  ceiling?: string;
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
  market?: { id: string; version: string; product?:string; reviewOnly?:boolean };
  finding?: { id: string; revision: number; source: string };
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
  costUnknown?: boolean;
  costKind?: string;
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
          : group === 'custom'
            ? approach.custom
            : item || approach[group],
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
      p.barriers,
      p.advantage,
      p.sources,
      p.terms,
      p.need,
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

export function routeIssue(topic: string, title: string, pool: Person[], p: Profile) {
  const live = (g: Audience) =>
    eligible(pool, g, 'observe', ['mixed', 'credit'].includes(p.model)).length > 0;
  const choose = (...choices: Audience[]) => choices.find(live) ?? 'custom';
  let group: Audience = 'prospect',
    goal: Plan['goal'] = 'reach';
  if (topic === 'debt' || /معوق|وصول|برگشت چک/.test(title)) {
    group = 'late';
    goal = 'collect';
  } else if (['return', 'service'].includes(topic) || /بازگشت|مجدد|وفادار/.test(title)) {
    group = choose('At Risk', 'Churned', 'repeat');
    goal = 'retain';
  } else if (['basket', 'sales'].includes(topic) || /مکمل|سبد/.test(title)) {
    group = choose('Opportunity', 'VIP', 'repeat');
    goal = 'revenue';
  } else if (['margin', 'costs', 'cash'].includes(topic)) {
    group = 'custom';
    goal = 'profit';
  } else if (
    ['convert', 'credit', 'price', 'follow', 'booking', 'stock', 'variety'].includes(topic) ||
    /انصراف|نخرید|قسط|پیش.پرداخت/.test(title)
  ) {
    group = live('inquiry') ? 'inquiry' : 'prospect';
    goal = 'convert';
  } else if (topic && !['reach', 'brand', 'ads', 'social', 'web', 'location'].includes(topic)) {
    group = 'custom';
    goal = 'revenue';
  }
  return { group, goal };
}
export function suggestions(p: Profile, group: Audience, goal: Plan['goal'], topic: string, title: string) {
  const rec = recommend(p, group, goal),
    guide = guideFor(p.industry);
  if (group === 'late' || (p.noContact && group !== 'prospect' && group !== 'custom')) return [rec.action];
  if (topic === 'stock' || topic === 'variety')
    return [
      'برای درخواست‌های بی‌پاسخ، کالای ناموجود و تعداد تقاضا را ثبت کنید.',
      'سه قلم پرتکرار را با زمان تأمین و حاشیه سود مقایسه کنید.',
    ];
  if (goal === 'profit')
    return [
      'برای پنج فاکتور اخیر، بهای کالا و هزینه مستقیم را با فروش خالص تطبیق دهید.',
      'پرهزینه‌ترین قلم را پیدا و قیمت دو تأمین‌کننده را با هزینه تحویل مقایسه کنید.',
    ];
  if (
    goal === 'convert' &&
    /پیش.پرداخت|اقساط|قسط/.test(title + ' ' + p.barriers) &&
    ['mixed', 'credit'].includes(p.model)
  ) {
    return [
      industryKey(p.industry) === 'jewelry'
        ? 'دو قطعه با وزن متفاوت نشان دهید و پیش‌پرداخت و اجرت هر دو را جدا بنویسید.'
        : 'پیش‌پرداخت دو گزینه موجود را در محدوده بودجه متقاضی مقایسه کنید.',
      'در برگه شرایط، مبلغ اولیه، هر قسط و جمع پرداخت را کنار هم نشان دهید.',
      'دلیل انصراف را از بین مبلغ اولیه، قسط و مدارک ثبت کنید.',
    ];
  }
  return [
    ...new Set([
      rec.action,
      goal === 'convert'
        ? 'در پایان مراجعه، یک دلیل اصلی خرید نکردن را از زبان متقاضی ثبت کنید.'
        : goal === 'retain'
          ? 'فاصله دو خرید آخر را بررسی و مانع بازگشت را ثبت کنید.'
          : goal === 'reach'
            ? 'برای هر مراجعه جدید، یک مسیر آشنایی با فروشگاه ثبت کنید.'
            : 'مبلغ خرید و تعداد اقلام هر فاکتور را ثبت کنید.',
      guide?.probe ? 'پرسش جلسه را بررسی کنید. ' + guide.probe : '',
    ]),
  ].filter(Boolean);
}

// Compare the actual selected customers for named batches. Dynamic audiences
// cannot be disjointly identified in advance.
export function overlapsAction(a: Plan, b: Plan) {
  const clean = (text: string) => text.trim().replace(/[\s\u200c]+/gu, ' ');
  if (a.group !== b.group || a.end < b.start || b.end < a.start || clean(a.action) !== clean(b.action))
    return false;
  if (!a.ids.length || !b.ids.length) return true;
  const chosen = new Set(a.ids);
  return b.ids.some((id) => chosen.has(id));
}
