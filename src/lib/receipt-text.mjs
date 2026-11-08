// «چاپگر مجازی» (migration 0164): the text of a receipt that the shop's own software printed, read into a draft sale
// against the store's products. Pure (tests/receipt-text.test.mjs). Nothing is guessed silently: a line that names no
// product is listed as unmatched, an amount that fits no reading falls back to the product list's price and says so,
// and the draft only says «جور است» when its lines add up to the receipt's own total. A person confirms every receipt.
import { normalize, bestProduct } from './voice-sale.mjs';
import { FA_DIGITS, latinDigit } from './digits.mjs';

const TOTAL = /(جمع ?کل|مبلغ ?کل|قابل ?پرداخت|جمع ?فاکتور|مبلغ ?قابل|جمع نهایی|total)/;
const DISCOUNT = /تخفیف/;
// header, footer and bookkeeping lines: never items
const META = /(شماره ?فاکتور|فاکتور ?شماره|تاریخ|ساعت|تلفن|آدرس|نشانی|کد ?اقتصادی|شناسه|صندوق|صندوقدار|فروشنده|کاربر|مالیات|عوارض|پرداختی|باقیمانده|مانده|دریافتی|سپاس|ممنون|خوش ?آمدید|www|http)/;
const FILLER = new Set(['عدد', 'تا', 'ریال', 'تومان', 'تومن', 'ر', 'ت', 'x', '×', '*', 'جمع', 'قیمت', 'فی', 'تعداد', 'واحد', 'کالا', 'شرح', 'مبلغ']);

function payOf(t) {
  if (/کارت ?به ?کارت|انتقال|واریز/.test(t)) return 'bank';
  if (/نسیه/.test(t)) return 'credit';
  if (/کارت ?خوان|کارتخوان|پوز|pos|کارت/.test(t)) return 'pos';
  if (/نقد/.test(t)) return 'cash';
  return null;
}

/** A line made comparable: Latin digits, no thousands separators, no punctuation (dates and times kept apart). */
function clean(line) {
  const l = String(line).replace(FA_DIGITS, latinDigit).replace(/(\d)[,٬،'’](?=\d{3}(?!\d))/g, '$1');
  return l;
}
const isDateOrTime = (l) => /\d{2,4}\s*[/\-.]\s*\d{1,2}\s*[/\-.]\s*\d{1,4}/.test(l) || /\b\d{1,2}:\d{2}\b/.test(l);

/** The price per unit in toman that the line's amount means: as is, per unit of a line total, or in rial. */
function readPrice(amounts, qty, catalog) {
  const cands = [];
  for (const a of amounts) {
    for (const [v, rial, total] of [[a, false, false], [a / qty, false, true], [a / 10, true, false], [a / 10 / qty, true, true]]) cands.push({ v, rial, total });
  }
  if (!(catalog > 0)) {
    // no list price to compare with: the smallest amount is the unit price (a line total is never smaller)
    return { price: Math.min(...amounts), rial: null, sure: false };
  }
  let best = null;
  for (const c of cands) {
    const r = Math.abs(Math.log(c.v / catalog));
    if (!best || r < best.r) best = { ...c, r };
  }
  if (best && best.r <= Math.log(2)) return { price: Math.round(best.v), rial: best.rial, sure: true };
  return { price: catalog, rial: null, sure: false };   // nothing near the list price: the list price, flagged
}

/**
 * text: the receipt as printed; products: [{ id, name, sale_price }].
 * @returns {{ items: { product_id: string, name: string, qty: number, price: number, price_from_list: boolean }[], total: number | null,
 *   discount: number, phone: string | null, pay: 'cash' | 'pos' | 'bank' | 'credit' | null, unmatched: string[], rial: boolean, matches: boolean }}
 */
export function parseReceiptText(text, products) {
  const lines = String(text ?? '').split(/\r?\n/).map((l) => l.trim()).filter(Boolean);
  const items = [], unmatched = [];
  let totalRaw = null, discountRaw = 0, phone = null, pay = null, rialVotes = 0, tomanVotes = 0;
  for (const raw of lines) {
    const l = clean(raw);
    // a mobile number on its own (0 or +98 first; spaces or dashes inside), never ten digits out of a longer number
    const m = l.match(/(?<![\d])(?:\+98|0098|0)9\d{2}[\s-]?\d{3}[\s-]?\d{4}(?![\d])/);
    if (m && !phone) phone = m[0].replace(/[\s-]/g, '').replace(/^(\+98|0098)/, '0');
    const t = normalize(l);
    pay = pay ?? payOf(t);
    const nums = (t.match(/\d+/g) ?? []).map(Number).filter((n) => n > 0);
    if (TOTAL.test(t)) { if (nums.length) totalRaw = Math.max(...nums); continue; }
    if (DISCOUNT.test(t)) { if (nums.length) discountRaw += Math.max(...nums); continue; }
    if (META.test(t) || isDateOrTime(l) || m) continue;
    const words = t.split(' ').filter((w) => w && !/^\d+$/.test(w) && !FILLER.has(w));
    if (!words.length || !nums.length) continue;
    const p = bestProduct(words, products);
    if (!p) { unmatched.push(raw); continue; }
    const amounts = nums.filter((n) => n >= 1000);
    const small = nums.filter((n) => n < 1000);
    const qty = Math.min(Math.max(small[0] ?? 1, 1), 999);
    const r = amounts.length ? readPrice(amounts, qty, Number(p.sale_price)) : { price: Number(p.sale_price), rial: null, sure: false };
    if (r.rial === true) rialVotes++; else if (r.rial === false) tomanVotes++;
    const same = items.find((i) => i.product_id === p.id && i.price === r.price);
    if (same) same.qty += qty; else items.push({ product_id: p.id, name: p.name, qty, price: r.price, price_from_list: !r.sure });
  }
  const rial = rialVotes > tomanVotes;
  const scale = (v) => (v == null ? null : Math.round(rial ? v / 10 : v));
  const sum = items.reduce((s, i) => s + i.qty * i.price, 0);
  const total = scale(totalRaw);
  const discount = total != null && total < sum ? sum - total : Math.min(scale(discountRaw) ?? 0, sum);
  const matches = total != null && items.length > 0 && Math.abs(sum - discount - total) <= Math.max(1000, total * 0.01);
  return { items, total, discount, phone, pay, unmatched, rial, matches };
}

/** A line printed in visual order (right-to-left printers without bidi send Persian reversed): back to reading order. */
export function visualToLogical(line) {
  return [...String(line)].reverse().join('').replace(/[0-9۰-۹A-Za-z.,٬،/:\-]+/g, (run) => [...run].reverse().join(''));
}

/** The reading of the receipt that finds more products: as sent, or each line turned from visual order. */
export function parseReceiptBest(text, products) {
  const a = parseReceiptText(text, products);
  const b = parseReceiptText(String(text ?? '').split(/\r?\n/).map(visualToLogical).join('\n'), products);
  return b.items.length > a.items.length ? { ...b, visual: true } : { ...a, visual: false };
}
