// «ثبت فروش با صدا»: what the seller said (or typed) — «دو تا شال نخی و یه جوراب، کارت‌خوان» — turned into sale rows,
// the payment and a phone number, matched against the store's own product names. Pure (tests/voice-sale.test.mjs).
// It only fills the form: the seller checks it and taps «ثبت فروش» as always.

const WORDS = { یک: 1, یه: 1, یکی: 1, دو: 2, دوتا: 2, سه: 3, چهار: 4, چار: 4, پنج: 5, شش: 6, شیش: 6, هفت: 7, هشت: 8, نه: 9, ده: 10,
  یازده: 11, دوازده: 12, سیزده: 13, چهارده: 14, پانزده: 15, پونزده: 15, شانزده: 16, شونزده: 16, هفده: 17, هیفده: 17, هجده: 18, هیجده: 18,
  نوزده: 19, بیست: 20, سی: 30, چهل: 40, پنجاه: 50 };
const UNITS = new Set(['تا', 'عدد', 'دونه', 'دانه', 'جفت', 'بسته', 'تای']);
const FILLER = new Set(['و', 'با', 'به', 'از', 'هم', 'رو', 'را', 'یک', 'یه', 'فروختم', 'فروش', 'خرید', 'برد', 'بردن', 'خریدن', 'خرید', 'دادم', 'لطفا']);

export function normalize(s) {
  return String(s ?? '')
    .replace(/[۰-۹]/g, (d) => String('۰۱۲۳۴۵۶۷۸۹'.indexOf(d))).replace(/[٠-٩]/g, (d) => String('٠١٢٣٤٥٦٧٨٩'.indexOf(d)))
    .replace(/ي/g, 'ی').replace(/ك/g, 'ک').replace(/[‌‏‎]/g, ' ')
    .replace(/[()«»"'.!?؟:;\-–—/]/g, ' ').replace(/\s+/g, ' ').trim().toLowerCase();
}
const tokens = (s) => normalize(s).split(' ').filter(Boolean);

function payOf(t) {
  if (/کارت ?به ?کارت|کارتبکارت|انتقال|واریز/.test(t)) return 'bank';
  if (/نسیه|بعدا میده|بعدا می ده|حساب/.test(t)) return 'credit';
  if (/کارتخوان|کارت خوان|پوز|کارت/.test(t)) return 'pos';
  if (/نقد/.test(t)) return 'cash';
  return null;
}

/**
 * The product the words point to: the most of its name's words heard (one of them 3+ letters); among equals, the one
 * with the larger share of its name heard; still equal = ambiguous, so none (the seller picks it by hand).
 */
function bestProduct(words, products) {
  const scored = [];
  for (const p of products) {
    const name = tokens(p.name).filter((w) => !/^\d+$/.test(w));
    if (!name.length) continue;
    const hit = name.filter((w) => words.some((x) => x === w || (w.length >= 4 && x.length >= 4 && (x.startsWith(w) || w.startsWith(x)))));
    if (!hit.some((w) => w.length >= 3)) continue;
    scored.push({ p, hits: hit.length, share: hit.length / name.length });
  }
  scored.sort((x, y) => y.hits - x.hits || y.share - x.share);
  const [a, b] = scored;
  if (!a || (b && b.hits === a.hits && b.share === a.share)) return null;
  return a.p;
}

/**
 * text: what was said; products: [{id, name, sale_price}]. Returns { items: [{product_id, name, qty, price}], pay, phone,
 * unmatched: [the parts no product matched] }. Quantities: digits or Persian number words (1–50), default 1.
 */
export function parseVoiceSale(text, products) {
  const t = normalize(text);
  const phone = (t.replace(/\s+/g, '').match(/(?:\+98|0098|0)?9\d{9}/) ?? [null])[0];
  const pay = payOf(t);
  const cleaned = t.replace(/(?:\+98|0098|0)?9(?:\s?\d){9}/g, ' ')
    .replace(/کارت ?به ?کارت|کارت ?خوان|کارتخوان|پوز|نقدی|نقد|نسیه|با کارت|کارت/g, ' ');
  const parts = cleaned.split(/ و |،|,|\bبا\b/).map((x) => x.trim()).filter(Boolean);
  const items = [], unmatched = [];
  for (const part of parts) {
    const words = part.split(' ');
    let qty = null;
    const rest = [];
    for (const w of words) {
      if (qty == null && /^\d{1,3}$/.test(w)) { qty = Number(w); continue; }
      if (qty == null && WORDS[w] != null && !(w === 'نه' && words.length === 1)) { qty = WORDS[w]; continue; }
      if (UNITS.has(w)) continue;
      rest.push(w);
    }
    const content = rest.filter((w) => !FILLER.has(w));
    if (!content.length) continue;
    const p = bestProduct(content, products);
    if (!p) { unmatched.push(part); continue; }
    const q = Math.min(Math.max(qty ?? 1, 1), 999);
    const same = items.find((i) => i.product_id === p.id);
    if (same) same.qty += q; else items.push({ product_id: p.id, name: p.name, qty: q, price: Number(p.sale_price) });
  }
  return { items, pay, phone: phone ? phone.replace(/^(\+98|0098)/, '0').replace(/^9/, '09') : null, unmatched };
}
