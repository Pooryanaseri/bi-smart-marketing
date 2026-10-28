// «کپشن کالا»: a ready caption for one product in three tones, from real facts only (price, real sales, real stock):
// no invented deadline or scarcity (GR-05) — stock is said only when it is the true count and low. Pure; tested in
// tests/caption.test.mjs.
import { toman } from './explain.mjs';
import { DAYS_FA } from './heatmap.mjs';

const int = new Intl.NumberFormat('fa-IR', { maximumFractionDigits: 0 });
export const TONES = { friendly: 'صمیمی', simple: 'ساده و کوتاه', formal: 'رسمی' };
const tag = (s) => `#${String(s).trim().replace(/[\s‌]+/g, '_').replace(/[^\p{L}\p{N}_]/gu, '')}`;

/**
 * p: { name, price, category?, buyers30?, onHand? }; o: { store, tone, slot?: {day, hour} (the store's best sales hour) }.
 * Returns { caption, hashtags, facts (what the caption says and where it came from), when (a suggestion, labelled) }.
 */
export function buildCaption(p, o) {
  const tone = TONES[o.tone] ? o.tone : 'friendly';
  const price = toman(p.price);
  const buyers = Number(p.buyers30) || 0;
  const stock = p.onHand == null ? null : Number(p.onHand);
  const facts = [`قیمت: ${price} (قیمت فروش ثبت‌شده)`];
  const lines = [];
  if (tone === 'friendly') lines.push(`${p.name} ✨`, `قیمت: ${price}`);
  else if (tone === 'simple') lines.push(`${p.name} — ${price}`);
  else lines.push(`${p.name}`, `قیمت: ${price}`);
  if (buyers >= 3) {
    facts.push(`${int.format(buyers)} خرید در ۳۰ روز اخیر (فاکتورهای معتبر)`);
    lines.push(tone === 'friendly' ? `این ماه ${int.format(buyers)} نفر انتخابش کردند 💛` : tone === 'formal' ? `این کالا در ماه گذشته ${int.format(buyers)} بار خریداری شده است.` : `${int.format(buyers)} خرید در این ماه.`);
  }
  if (stock != null && stock > 0 && stock <= 3) {
    facts.push(`موجودی واقعی امروز: ${int.format(stock)} عدد`);
    lines.push(tone === 'formal' ? `موجودی فعلی: ${int.format(stock)} عدد.` : `موجودی: ${int.format(stock)} عدد.`);
  }
  if (stock === 0) return { caption: null, hashtags: [], facts: [...facts, 'موجودی صفر: برای کالای ناموجود پست نگذارید'], when: null };
  lines.push(tone === 'friendly' ? `برای سفارش یا دیدن از نزدیک، دایرکت بدید 🙏\n${o.store}` : tone === 'formal' ? `جهت سفارش با ${o.store} در ارتباط باشید.` : `سفارش: دایرکت · ${o.store}`);
  const hashtags = [...new Set([o.store, p.category, p.name.split(/\s+/)[0]].filter(Boolean).map(tag))].filter((h) => h.length > 2);
  const when = o.slot ? {
    text: `${DAYS_FA[o.slot.day]} حدود ساعت ${int.format(Math.max(o.slot.hour - 1, 0))}`,
    why: `پرسودترین ساعت فروش شما ${DAYS_FA[o.slot.day]} ساعت ${int.format(o.slot.hour)} است؛ پست کمی پیش از آن دیده می‌شود (فرض، نه اندازه‌گیری اینستاگرام).`,
  } : null;
  return { caption: lines.join('\n'), hashtags, facts, when };
}
