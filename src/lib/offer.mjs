// «پیشنهاد مقاومت‌ناپذیر» and «برنامه محتوای هفته» (L3): pure builders, tested in tests/offer.test.mjs.
// Offer = a bestseller + the item its buyers also take (the bundle analysis' GR-06-gated discount) + a cheap bonus +
// the owner's real guarantee. Only true facts; no deadline, no scarcity (GR-05); kept only while it adds profit (GR-06).
import { toman } from './explain.mjs';

const int = new Intl.NumberFormat('fa-IR', { maximumFractionDigits: 0 });

/**
 * @param {{ anchor: { id: string, name: string, price: number }, companion: { id: string, name: string, price: number,
 *   discountPct: number, unitProfit: number, dead: boolean }, bonus?: { id: string, name: string, price: number, cost: number } | null,
 *   guaranteeDays?: number | null, store: string }} o
 *   companion.unitProfit: what one companion leaves at the discounted price (the bundle analysis' figure)
 */
export function buildOffer({ anchor, companion, bonus = null, guaranteeDays = null, store }) {
  const d = Math.max(0, Number(companion.discountPct) || 0);
  const companionPrice = Math.round(companion.price * (1 - d / 100));
  // a bonus is kept only if cheap: at most 30% of what the companion leaves, and the offer still adds profit
  const keepBonus = bonus && bonus.cost > 0 && bonus.cost <= 0.3 * companion.unitProfit && companion.unitProfit - bonus.cost > 0 ? bonus : null;
  const extraProfit = Math.round(companion.unitProfit - (keepBonus ? keepBonus.cost : 0));
  const price = anchor.price + companionPrice;
  const full = anchor.price + companion.price + (keepBonus ? keepBonus.price : 0);
  const ok = extraProfit > 0;
  const lines = [`${anchor.name} + ${companion.name}${d > 0 ? ` (${int.format(d)}٪ تخفیف روی ${companion.name})` : ''}${keepBonus ? ` + ${keepBonus.name} هدیه` : ''}`];
  const text = [
    `✨ پیشنهاد این هفته ${store}`,
    ...lines,
    `قیمت: ${toman(price)}${full > price ? ` (جدا جدا: ${toman(full)})` : ''}`,
    ...(guaranteeDays ? [`ضمانت: تا ${int.format(guaranteeDays)} روز اگر راضی نبودید، پس می‌گیریم.`] : []),
    'برای سفارش پیام بدهید.',
  ].join('\n');
  return {
    ok, price, full, extraProfit, bonus: keepBonus, bonusDropped: Boolean(bonus) && !keepBonus, discountPct: d, text,
    why: [
      `${companion.name} را خریداران ${anchor.name} معمولاً با آن برمی‌دارند (تحلیل سبد).`,
      companion.dead ? `${companion.name} مدتی است فروش نرفته؛ این پیشنهاد پول خوابیده آن را برمی‌گرداند.` : null,
      ok ? `هر فروش این پیشنهاد نسبت به فروش تنهای ${anchor.name}، ${toman(extraProfit)} سود بیشتر می‌گذارد${keepBonus ? ` (هزینه هدیه، ${toman(keepBonus.cost)}، کم شده است)` : ''}.`
        : 'این ترکیب سود اضافه ندارد و پیشنهاد نمی‌شود.',
    ].filter(Boolean),
  };
}

/** The cheapest bonus that still looks like a gift: in stock, not in the offer, cost > 0, best price-to-cost. */
export function pickBonus(products, exclude, maxCost) {
  return products
    .filter((p) => !exclude.includes(p.id) && p.cost > 0 && p.cost <= maxCost && p.price > p.cost && (p.onHand == null || p.onHand > 0))
    .sort((a, b) => b.price / b.cost - a.price / a.cost || a.cost - b.cost)[0] ?? null;
}

const DAYS = ['شنبه', 'یکشنبه', 'دوشنبه', 'سه‌شنبه', 'چهارشنبه', 'پنجشنبه', 'جمعه'];

/**
 * 5–7 ready posts for the week, each from a real fact of the store; missing facts are skipped, never invented.
 * @param {{ store: string, bestseller?: { name: string, buyers: number } | null, newArrivals?: string[], offerText?: string | null,
 *   quote?: string | null, occasion?: { title: string, date: string, daysAway: number } | null, giftText?: string | null,
 *   favourite?: { category: string, buyers: number } | null }} f
 */
export function buildWeekPlan(f) {
  const items = [];
  if (f.bestseller && f.bestseller.buyers > 0) items.push({ title: 'پرفروش‌ترین هفته', why: `${int.format(f.bestseller.buyers)} نفر در ۷ روز اخیر خریدند`,
    text: `پرفروش‌ترین کالای این هفته ${f.store}: ${f.bestseller.name}\n${int.format(f.bestseller.buyers)} نفر این هفته انتخابش کردند. اگر خواستید، پیام بدهید.` });
  if (f.newArrivals?.length) items.push({ title: 'تازه رسیده', why: 'کالاهای ثبت‌شده در ۱۴ روز اخیر',
    text: `تازه رسیده در ${f.store}:\n${f.newArrivals.slice(0, 4).map((n) => `• ${n}`).join('\n')}\nبرای دیدن از نزدیک یا سفارش پیام بدهید.` });
  if (f.offerText) items.push({ title: 'پیشنهاد این هفته', why: 'از «پیشنهاد مقاومت‌ناپذیر» بالای همین صفحه', text: f.offerText });
  if (f.occasion) items.push({ title: f.occasion.title, why: `در تقویم مناسبت‌ها: ${int.format(f.occasion.daysAway)} روز دیگر`,
    text: `${f.occasion.title} نزدیک است (${f.occasion.date}). اگر برای آن خریدی دارید، از همین حالا در ${f.store} کنار می‌گذاریم.` });
  if (f.quote) items.push({ title: 'حرف مشتری', why: 'نظر ۵ ستاره یک مشتری؛ پیش از انتشار از خودش اجازه بگیرید',
    text: `«${f.quote}»\n— یکی از مشتریان ${f.store}` });
  if (f.giftText) items.push({ title: 'هدیه خرید اول', why: 'پیوند هدیه فعال شما در «هدیه و استوری»', text: f.giftText });
  if (f.favourite && f.favourite.buyers > 0) items.push({ title: 'محبوب مشتری‌ها', why: `${int.format(f.favourite.buyers)} مشتری در ۳۰ روز از این دسته خریدند`,
    text: `محبوب‌ترین دسته این ماه در ${f.store}: ${f.favourite.category}. کدام را بیشتر دوست دارید؟ در نظرها بگویید.` });
  return items.slice(0, 7).map((it, i) => ({ ...it, day: DAYS[i] }));
}
