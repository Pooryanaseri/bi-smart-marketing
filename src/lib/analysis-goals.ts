const root = '/goal/decisions';
const sources = {
  customers: { label: 'رفتار و وفاداری مشتریان', kinds: ['winback', 'reactivation', 'vip_care', 'second_purchase', 'loyalty_upgrade'] },
  basket: { label: 'فروش مکمل', kinds: ['cross_sell'] },
  replenishment: { label: 'یادآوری خرید دوباره', kinds: ['replenishment'] },
  acquisition: { label: 'جذب و فعال‌سازی مشتری', kinds: ['welcome', 'referral_invite', 'second_purchase'] },
};

export function analysisSource(value: unknown) {
  return typeof value === 'string' && Object.prototype.hasOwnProperty.call(sources, value)
    ? sources[value as keyof typeof sources] : undefined;
}

const destinations: Record<string, [string, string]> = {
  forecast: [root+'#purchase-goal', 'مقایسه سفارش‌ها بر اساس کسری درآمد'],
  products: [root+'#purchase-goal', 'مقایسه سفارش‌ها بر اساس کسری درآمد'],
  report: [root+'#goal-results', 'مشاهده نتیجه اقدامات دوره هدف'],
  uplift: [root+'#goal-results', 'مقایسه فروش ثبت‌شده با اثر کمپین'],
  models: [root+'#goal-results', 'بررسی نتیجه واقعی اقدامات'],
  competitors: ['/goal?tab=how#lever-price', 'سهم اصلاح قیمت در هدف سود'],
  gifts: [root+'?source=acquisition', 'اولویت اقدامات جذب مشتری برای هدف دوره'],
  hours: ['/goal?tab=week', 'بررسی تغییر فروش این هفته'],
  tourist: ['/goal?tab=week', 'بررسی تغییر فروش این هفته'],
  team: ['/goal?tab=team', 'مشاهده سهم تیم در هدف'],
  accounting: ['/goal#costs-h', 'مشاهده سود دوره پس از هزینه‌ها'],
};
for (const [page, lever] of Object.entries({pricing:'price', wholesale:'wholesale', returns:'leaks', leaks:'leaks', preorders:'preorders', inquiries:'inquiries', carts:'carts'})) {
  destinations[page] = ['/goal?tab=how#lever-'+lever, 'بررسی سهم این اقدام در هدف سود'];
}
for (const page of ['calendar','content','insights','kpi','service-review']) {
  destinations[page] = [root, 'اولویت اقدامات برای کسری درآمد دوره'];
}
export function analysisGoalLink(path: string) {
  const page = path.split('/')[1];
  return analysisSource(page) ? [root+'?source='+page, 'اولویت اقدامات '+analysisSource(page)!.label+' برای هدف دوره'] :
    Object.prototype.hasOwnProperty.call(destinations, page) ? destinations[page] : undefined;
}
