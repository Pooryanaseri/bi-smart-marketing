type Profile = { sales_channels: string[]; purchase_cycle: string; industry_key: string };
type Signals = {
  web: boolean;
  season: boolean;
  bulk: boolean;
  orders: boolean;
  prices: boolean;
  pairs: boolean;
  hours: boolean;
  credit: boolean;
};
export function hiddenTools(profile: Profile | null, signals: Partial<Signals>, folded: string[]) {
  const channels = profile?.sales_channels ?? [];
  const hidden = new Set(folded.filter((url) => url !== '/calendar'));
  const show = (path: string, enabled: boolean) => (enabled ? hidden.delete(path) : hidden.add(path));
  show('/wholesale', channels.includes('wholesale') || !!signals.bulk);
  show('/carts', channels.includes('website') || !!signals.web);
  show('/preorders', !!signals.orders);
  show('/tourist', profile?.industry_key === 'handicraft' || !!signals.season);
  show('/competitors', !!signals.prices);
  show('/basket', !!signals.pairs);
  show('/hours', !!signals.hours);
  show('/accounting?tab=cheques', !!signals.credit);
  if (!profile?.purchase_cycle) hidden.add('/replenishment');
  return [...hidden];
}

export type Destination = readonly [string, string];
type Area = { title: string; links: Destination[] };
export const ownerMenu: Area[] = [
  {
    title: 'حسابداری',
    links: [
      ['/accounting', 'دفاتر و حساب اشخاص'],
      ['/accounting?tab=money', 'دریافت، پرداخت و هزینه'],
      ['/accounting?tab=cheques', 'چک‌ها'],
      ['/tax', 'سامانه مؤدیان'],
      ['/import', 'ورود داده'],
    ],
  },
  {
    title: 'هوش مشتری',
    links: [
      ['/customers', 'مشتریان و رفتار خرید'],
      ['/customers/groups', 'گروه‌بندی مشتریان'],
      ['/#follow-up', 'پیگیری هوشمند مشتریان'],
    ],
  },
  {
    title: 'هوش فروش',
    links: [
      ['/report', 'گزارش عملکرد'],
      ['/goal', 'هدف درآمد و سود'],
      ['/inquiries', 'فرصت‌های فروش'],
      ['/forecast', 'پیش‌بینی فروش و تأمین'],
      ['/hours', 'ساعت‌های شلوغ'],
    ],
  },
  {
    title: 'هوش کالا و موجودی',
    links: [
      ['/products', 'کالا و موجودی'],
      ['/basket', 'فروش مکمل'],
      ['/forecast#buy-h', 'تأمین کالا'],
    ],
  },
  {
    title: 'هوش مالی',
    links: [
      ['/leaks', 'مدیریت سودآوری'],
      ['/wholesale', 'قیمت عمده'],
    ],
  },
  {
    title: 'هوش بازاریابی',
    links: [
      ['/acquisition', 'جذب مشتری'],
      ['/report#campaigns-h', 'کمپین‌ها و نتایج'],
      ['/calendar', 'تقویم بازاریابی'],
    ],
  },
  {
    title: 'هوش بازار و رقبا',
    links: [
      ['/competitors', 'قیمت رقبا'],
      ['/tourist', 'فصل گردشگری'],
    ],
  },
  {
    title: 'پرونده رشد',
    links: [
      ['/growth', 'روند رشد و جلسات'],
      ['/growth/diagnosis', 'عارضه‌یابی'],
      ['/decisions', 'پیشنهاد و اقدام'],
    ],
  },
];
export const workspaces: Destination[][] = [
  [
    ['/sell', 'ثبت فروش'],
    ['/sell#missed', 'عدم خرید'],
    ['/returns', 'مرجوعی'],
    ['/preorders', 'پیش‌فروش'],
  ],
  [
    ['/inquiries', 'استعلام‌ها'],
    ['/carts', 'سبدهای نیمه‌کاره'],
    ['/preorders', 'پیش‌فروش'],
  ],
  [
    ['/report', 'گزارش عملکرد'],
    ['/kpi', 'عددهای مهم'],
    ['/report#campaigns-h', 'کمپین‌ها'],
    ['/uplift', 'اثر کمپین‌ها'],
  ],
  [
    ['/calendar', 'مناسبت‌ها'],
    ['/content', 'محتوای هفته'],
    ['/gifts', 'هدیه و استوری'],
  ],
  [
    ['/leaks', 'نشتی سود'],
    ['/pricing', 'قیمت و تخفیف'],
    ['/wholesale', 'قیمت عمده'],
  ],
  [
    ['/forecast', 'پیش‌بینی فروش'],
    ['/forecast#buy-h', 'برنامه تأمین'],
    ['/hours', 'ساعت‌های شلوغ'],
  ],
  [
    ['/customers', 'مشتریان'],
    ['/customers/groups', 'گروه‌ها'],
    ['/#follow-up', 'پیگیری امروز'],
    ['/replenishment', 'یادآوری خرید مجدد'],
  ],
  [
    ['/growth', 'پرونده رشد'],
    ['/growth/diagnosis', 'عارضه‌یابی'],
    ['/growth#human', 'جلسات و مشورت'],
    ['/decisions', 'پیشنهاد و اقدام'],
    ['/decisions#evidence-panel', 'یافته‌ها و نتایج'],
    ['/service-review', 'گزارش همکاری'],
  ],
  [
    ['/competitors', 'قیمت رقبا'],
    ['/tourist', 'گردشگری'],
  ],
];
export const account: Destination[] = [
  ['/settings', 'تنظیمات'],
  ['/billing', 'اشتراک و گزارش دوره'],
  ['/guide', 'راهنما'],
  ['/care', 'ارتباط با سرپرست و ثبت شکایت'],
];
