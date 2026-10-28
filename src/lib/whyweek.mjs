// «چرا این هفته؟» (migration 0152 gives the figures): the change in a week's net profit against a usual week, split
// into three causes that multiply to it — invoices × average invoice × margin — with the log-mean (LMDI) split, so the
// three parts add up exactly to the change. Plain sentences; the numbers come with them (GR-09).

const fa = new Intl.NumberFormat('fa-IR', { maximumFractionDigits: 0 });
const fa1 = new Intl.NumberFormat('fa-IR', { maximumFractionDigits: 1 });
const n = (v) => Number(v) || 0;
export function money(v) {
  const a = Math.abs(Math.round(n(v)));
  if (a >= 1e6) return `${fa1.format(Math.round(a / 1e5) / 10)} میلیون تومان`;
  if (a >= 1e4) return `${fa.format(Math.round(a / 1e3))} هزار تومان`;
  return `${fa.format(a)} تومان`;
}
const L = (a, b) => (a === b ? a : (a - b) / (Math.log(a) - Math.log(b)));

/** The three parts of the change (they add up to week − usual), or null when any figure is not positive. */
export function splitChange(week, usual) {
  const w = { o: n(week.orders), r: n(week.revenue), p: n(week.net_profit) };
  const u = { o: n(usual.orders), r: n(usual.revenue), p: n(usual.net_profit) };
  if ([w.o, w.r, w.p, u.o, u.r, u.p].some((x) => x <= 0)) return null;
  const l = L(w.p, u.p);
  return {
    orders: l * Math.log(w.o / u.o),
    basket: l * Math.log((w.r / w.o) / (u.r / u.o)),
    margin: l * Math.log((w.p / w.r) / (u.p / u.r)),
  };
}

const CAUSES = {
  orders: { up: 'فاکتور بیشتر', down: 'فاکتور کمتر', fix: 'مشتری کمتری آمده: تماس‌های امروز و کمپین بازگشت را ببینید.', link: '/' },
  basket: { up: 'سبد بزرگ‌تر', down: 'سبد کوچک‌تر', fix: 'هر فاکتور کوچک‌تر شده: پیشنهاد کالای مکمل سر صندوق و «سبد و باندل».', link: '/basket' },
  margin: { up: 'حاشیه سود بیشتر', down: 'حاشیه سود کمتر', fix: 'از هر فروش سود کمتری مانده: «نشتی سود» (تخفیف دستی، قیمت عقب‌مانده) را ببینید.', link: '/leaks' },
};

/**
 * d: week_drivers jsonb; neededWeek: the goal's profit needed per week, if any. Returns the headline, the causes in
 * order of size with their toman, the products that moved most, and one next step (for the biggest cause holding
 * the week back).
 */
export function whyWeek(d, neededWeek = null) {
  const w = d.week, u = d.usual;
  const diff = n(w.net_profit) - n(u.net_profit);
  const parts = splitChange(w, u);
  const causes = parts ? Object.entries(parts).map(([key, v]) => ({ key, amount: Math.round(v), label: CAUSES[key][v >= 0 ? 'up' : 'down'] }))
    .sort((a, b) => Math.abs(b.amount) - Math.abs(a.amount)) : [];
  const tone = n(u.net_profit) <= 0 && n(w.net_profit) <= 0 ? 'none' : Math.abs(diff) < 0.05 * Math.abs(n(u.net_profit)) ? 'flat' : diff > 0 ? 'good' : 'bad';
  const headline = tone === 'none' ? 'این هفته و هفته‌های قبل سودی ثبت نشده است.'
    : `سود خالص این هفته ${money(w.net_profit)}؛ ${tone === 'flat' ? 'تقریباً مثل یک هفته معمول' : `${money(diff)} ${diff > 0 ? 'بیشتر' : 'کمتر'} از یک هفته معمول`} (${money(u.net_profit)}).`;
  const goal = neededWeek != null && neededWeek > 0
    ? (n(w.net_profit) >= neededWeek ? `از سود لازم هفته برای هدف (${money(neededWeek)}) جلوتر است.` : `${money(neededWeek - n(w.net_profit))} کمتر از سود لازم هفته برای هدف (${money(neededWeek)}).`)
    : null;
  const worst = causes.find((c) => c.amount < 0);
  return {
    tone, headline, goal, causes,
    buyers: { week: n(w.buyers), returning: n(w.returning), new: n(w.new), usual: n(u.buyers) },
    down: d.products?.down ?? [], up: d.products?.up ?? [],
    next: tone !== 'good' && worst ? { text: CAUSES[worst.key].fix, link: CAUSES[worst.key].link } : null,
    line: tone === 'none' ? null : `این هفته: ${headline.replace('سود خالص این هفته ', '')}${causes[0] ? ` بیشترین اثر: ${causes[0].label} (${money(causes[0].amount)}).` : ''}`,
  };
}
