export const capabilities = {
  today: 'صفحه امروز و خلاصه فعالیت',
  goal: 'اهداف و برنامه رشد',
  customers: 'پرونده مشتریان و پیگیری‌ها',
  sales: 'ثبت فروش و سفارش‌ها',
  products: 'کالا، موجودی و سبد خرید',
  finance: 'سودآوری و قیمت خرید',
  tax: 'مشخصات و فاکتورهای مالیاتی',
  marketing: 'کمپین‌ها و پیشنهادها',
  market: 'بازار و رقبا',
  assistant: 'کیمیاگر',
  status: 'وضعیت سامانه',
  import: 'ورود گروهی فایل',
  accounting: 'عملیات مجاز حسابداری',
  settings: 'مشاهده تنظیمات و آماده‌سازی محتوا',
  activation: 'فعال‌سازی اشتراک پرداخت‌شده',
  tasks: 'مشاهده و ثبت کارهای پشتیبانی',
  export: 'دریافت خروجی فایل',
  reports: 'گزارش‌ها و پیش‌بینی',
} as const;
export type Area = keyof typeof capabilities;
export const areas = Object.keys(capabilities) as Area[];
// Mixed pages require all the data groups that they expose.
const routes: Record<string, Area[]> = {
  '': ['today', 'goal', 'finance', 'customers', 'marketing', 'reports', 'sales', 'products'],
  today: ['today'],
  goal: ['goal', 'finance', 'reports'],
  customers: ['customers', 'finance'],
  models: ['customers', 'reports'],
  inquiries: ['customers'],
  carts: ['customers'],
  preorders: ['sales', 'customers'],
  sell: ['sales', 'customers', 'products'],
  forecast: ['reports', 'products'],
  hours: ['reports'],
  kpi: ['reports', 'finance'],
  insights: ['reports', 'finance', 'marketing'],
  products: ['products', 'finance'],
  basket: ['products', 'finance'],
  returns: ['products', 'sales', 'customers'],
  report: ['reports', 'marketing', 'finance', 'customers'],
  uplift: ['marketing', 'reports'],
  replenishment: ['marketing', 'customers'],
  acquisition: ['marketing', 'finance'],
  gifts: ['marketing', 'customers'],
  content: ['marketing'],
  calendar: ['marketing'],
  leaks: ['finance'],
  pricing: ['finance', 'products'],
  wholesale: ['finance', 'products'],
  competitors: ['market', 'products'],
  tourist: ['market'],
  accounting: ['accounting', 'sales', 'customers', 'products', 'finance'],
  tax: ['tax', 'customers', 'sales'],
  import: ['import', 'customers', 'products', 'sales', 'finance'],
  settings: ['settings', 'finance'],
  status: ['status'],
  'service-review': ['reports', 'goal', 'finance'],
  assistant: ['assistant', 'goal', 'customers', 'finance', 'sales', 'products', 'reports', 'marketing', 'market'],
  export: ['export'],
  support: [],
  care: [],
  oversight: [],
  guide: [],
  login: [],
  signup: [],
  admin: [],
  team: [],
  billing: [],
};
export function permitted(blocked: string[], path: string) {
  const key = path.replace(/^\//, '').split(/[/?#]/)[0];
  const needs = routes[key];
  return !blocked.length || (!!needs && !needs.some((k) => blocked.includes(k)));
}
export function apiAllowed(blocked: string[], path: string) {
  const area = path.split('/')[3];
  const groups: Record<string, string> = {
    analytics: 'report',
    assistant: 'assistant',
    bundles: 'basket',
    campaigns: 'report',
    competitors: 'competitors',
    corrections: 'insights',
    customers: 'customers',
    inventory: 'products',
    loyalty: 'customers',
    models: 'models',
    referrals: 'customers',
    suggestions: 'insights',
    wallet: 'customers',
  };
  return !blocked.length || (!!groups[area] && permitted(blocked, groups[area]));
}
