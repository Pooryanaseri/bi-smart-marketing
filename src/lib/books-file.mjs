// Purchases and expenses as accounting software exports them (Hesabfa, Sepidar, Holoo, Mahak, Hamkaran… or any
// sheet) -> purchase documents and expense documents for the app's books (acc_purchase / acc_expense, 0061). Pure and
// tested (tests/books-file.test.mjs). With them, products carry their real purchase cost (moving average), stock
// comes in, and the month's fixed costs come from the books: the profit figures stop being estimates.
// Headers are found by name; dates Jalali, Gregorian or Excel serials; Persian digits; rial or toman. Every skipped row
// is counted with its reason; nothing is guessed silently.
import { createHash } from 'node:crypto';
import { parseDate, parseNumber } from './sales-file.mjs';
import { FA_DIGITS, latinDigit } from './digits.mjs';

export { BOOK_FIELDS, BOOK_FIELD_FA } from './books-fields.mjs';

// spellings in Iranian exports (normalized: no spaces/ZWNJ, Persian ی/ک, lower case)
const SYN = {
  purchase: {
    date: ['تاریخ', 'تاریخفاکتور', 'تاریخخرید', 'تاریخسند', 'تاریخصدور', 'date', 'invoicedate'],
    invoice: ['شمارهفاکتور', 'شفاکتور', 'شمارهفاکتورخرید', 'فاکتور', 'شمارهسند', 'شماره', 'شمارهمرجع', 'مرجع', 'invoice', 'invoiceno', 'reference'],
    supplier: ['تامینکننده', 'تأمینکننده', 'نامتامینکننده', 'فروشنده', 'نامفروشنده', 'طرفحساب', 'نامطرفحساب', 'شخص', 'نامشخص', 'supplier', 'vendor'],
    product: ['نامکالا', 'کالا', 'شرحکالا', 'شرح', 'کالاخدمات', 'نامکالاوخدمات', 'شرحکالاخدمات', 'محصول', 'ناممحصول', 'عنوانکالا', 'product', 'productname', 'item', 'itemname', 'description'],
    sku: ['کدکالا', 'کدمحصول', 'کد', 'بارکد', 'sku', 'productcode', 'itemcode', 'barcode'],
    quantity: ['تعداد', 'مقدار', 'تعدادمقدار', 'qty', 'quantity'],
    unit_cost: ['فی', 'فیخرید', 'قیمتواحد', 'فیواحد', 'مبلغواحد', 'قیمتخرید', 'قیمتخریدواحد', 'unitcost', 'unitprice', 'price', 'cost'],
    line_total: ['مبلغکل', 'جمع', 'جمعکل', 'مبلغ', 'مبلغکلردیف', 'جمعمبلغ', 'مبلغخرید', 'total', 'linetotal', 'amount'],
    discount: ['تخفیف', 'مبلغتخفیف', 'discount'],
    tax: ['مالیات', 'مالیاتوعوارض', 'مالیاتبرارزشافزوده', 'ارزشافزوده', 'عوارض', 'tax', 'vat'],
  },
  expense: {
    date: ['تاریخ', 'تاریخسند', 'تاریخپرداخت', 'تاریخهزینه', 'date'],
    title: ['عنوان', 'عنوانهزینه', 'سرفصل', 'سرفصلهزینه', 'نوعهزینه', 'هزینه', 'حساب', 'نامحساب', 'بابت', 'شرححساب', 'دستهبندی', 'گروه', 'category', 'title', 'account', 'expense'],
    amount: ['مبلغ', 'مبلغهزینه', 'بدهکار', 'مبلغبدهکار', 'جمع', 'مبلغکل', 'amount', 'debit', 'total'],
    note: ['شرح', 'توضیح', 'توضیحات', 'شرحسند', 'description', 'note', 'memo'],
  },
};
const norm = (h) => String(h ?? '').replace(/[يى]/g, 'ی').replace(/ك/g, 'ک').replace(/[\s‌‏‎_\-./()]+/g, '').toLowerCase();
const latin = (v) => String(v ?? '').replace(FA_DIGITS, latinDigit);
const hash = (s, n = 10) => createHash('sha256').update(s).digest('hex').slice(0, n).toUpperCase();

/** The header row and which column fills which field, for a purchases or an expenses file. */
export function detectBookColumns(rows, kind) {
  const look = new Map(Object.entries(SYN[kind]).flatMap(([f, ns]) => ns.map((n) => [n, f])));
  let best = { row: -1, map: {}, hits: 0 };
  for (let r = 0; r < Math.min(rows.length, 15); r++) {
    const map = {};
    rows[r].forEach((h, i) => { const f = look.get(norm(h)); if (f && map[f] === undefined) map[f] = i; });
    const hits = Object.keys(map).length;
    if (hits > best.hits) best = { row: r, map, hits };
  }
  return { headerRow: best.row, map: best.map, headers: best.row >= 0 ? rows[best.row].map((h) => String(h ?? '').trim()) : [] };
}

/** Which kind a sheet looks like: lines of goods (a quantity and a product) are purchases; otherwise expenses. */
export function guessKind(rows) {
  const p = detectBookColumns(rows, 'purchase');
  return p.map.quantity !== undefined && (p.map.product !== undefined || p.map.sku !== undefined) ? 'purchase' : 'expense';
}

const skipNote = (row) => /جمع|مجموع|total/i.test(row.join(' '));

/**
 * Purchase rows -> purchase documents (one per invoice number and supplier, or per day and supplier), amounts in toman.
 * @param {string[][]} rows @param {{ headerRow: number, map: Record<string, number> }} cols
 * @param {{ unit?: 'rial'|'toman', from?: string | null }} o  from: rows dated before it are left out (opening stock)
 */
export function toPurchases(rows, cols, { unit = 'rial', from = null } = {}) {
  const k = unit === 'rial' ? 0.1 : 1;
  const get = (row, f) => (cols.map[f] === undefined ? '' : String(row[cols.map[f]] ?? '').trim());
  const skipped = { totals: 0, no_date: 0, no_product: 0, no_amount: 0, returns: 0, before: 0 };
  const docs = new Map();
  for (const row of rows.slice(cols.headerRow + 1)) {
    const name = get(row, 'product'), sku = get(row, 'sku'), date = parseDate(get(row, 'date'));
    if (!date && skipNote(row)) { skipped.totals++; continue; }
    if (!name && !sku) { skipped.no_product++; continue; }
    if (!date) { skipped.no_date++; continue; }
    const qty = parseNumber(get(row, 'quantity')) ?? 1;
    const unitRaw = parseNumber(get(row, 'unit_cost')), totalRaw = parseNumber(get(row, 'line_total'));
    if (qty < 0 || (totalRaw ?? 0) < 0 || /برگشت|مرجوع/.test(row.join(' '))) { skipped.returns++; continue; }
    const discount = Math.max(0, (parseNumber(get(row, 'discount')) ?? 0) * k);
    const gross = unitRaw !== null ? unitRaw * k * qty : totalRaw !== null ? totalRaw * k + discount : null;
    if (gross === null || !(gross > 0) || !(qty > 0)) { skipped.no_amount++; continue; }
    if (from && date < from) { skipped.before++; continue; }
    const q = Math.max(1, Math.round(qty));                       // the books count whole units
    const supplier = (get(row, 'supplier') || 'تأمین‌کننده نامشخص').slice(0, 80);
    const ref = latin(get(row, 'invoice')).slice(0, 60) || null;
    const key = ref ? `${supplier}|${ref}` : `${supplier}|${date}`;
    const d = docs.get(key) ?? { supplier, reference: ref, date, tax: 0, items: [] };
    if (date < d.date) d.date = date;
    d.tax += Math.max(0, (parseNumber(get(row, 'tax')) ?? 0) * k);
    d.items.push({
      sku: sku ? latin(sku).toUpperCase().slice(0, 60) : `N-${hash(norm(name || sku))}`, name: (name || sku).slice(0, 120),
      quantity: q, unit_cost: Math.round((gross - discount) / q),
    });
    docs.set(key, d);
  }
  const purchases = [...docs.values()].map((d) => ({
    ...d, tax: Math.round(d.tax),
    // the same document in the same file always gets the same key: importing the file again changes nothing
    key: `file:${hash(JSON.stringify([d.supplier, d.reference, d.date, d.items]), 32)}`,
  }));
  return { purchases, skipped };
}

/**
 * Expense rows -> expense documents (amounts in toman). Two equal rows (same day, title, amount) are two expenses,
 * each with its own key (by occurrence), so the file can be imported again without doubling them.
 */
export function toExpenses(rows, cols, { unit = 'rial', from = null } = {}) {
  const k = unit === 'rial' ? 0.1 : 1;
  const get = (row, f) => (cols.map[f] === undefined ? '' : String(row[cols.map[f]] ?? '').trim());
  const skipped = { totals: 0, no_date: 0, no_amount: 0, no_title: 0, before: 0 };
  const seen = new Map(), expenses = [];
  for (const row of rows.slice(cols.headerRow + 1)) {
    const date = parseDate(get(row, 'date'));
    if (!date && skipNote(row)) { skipped.totals++; continue; }
    if (!date) { skipped.no_date++; continue; }
    const amount = (parseNumber(get(row, 'amount')) ?? 0) * k;
    if (!(amount > 0)) { skipped.no_amount++; continue; }
    const title = (get(row, 'title') || get(row, 'note')).slice(0, 80);
    if (!title) { skipped.no_title++; continue; }
    if (from && date < from) { skipped.before++; continue; }
    const id = `${date}|${norm(title)}|${Math.round(amount)}`;
    const n = (seen.get(id) ?? 0) + 1;
    seen.set(id, n);
    expenses.push({ date, title, amount: Math.round(amount), note: get(row, 'note').slice(0, 200) || null, key: `file:${hash(`${id}|${n}`, 32)}` });
  }
  return { expenses, skipped };
}

// a title -> the books' standard expense accounts (0060 chart), by the words it contains
const ACCOUNT_WORDS = [
  ['اجاره', /اجاره|رهن|کرایهمغازه/], ['حقوق و دستمزد', /حقوق|دستمزد|بیمه|کارگر|پاداش|عیدی|اضافهکار/],
  ['تبلیغات و بازاریابی', /تبلیغ|بازاریابی|آگهی|اینستاگرام|کمپین/], ['هزینه ارسال', /ارسال|پیک|پست|حمل|باربری|تیپاکس/],
  ['کارمزد بانک و درگاه', /کارمزد|بانک|درگاه|کارتخوان/], ['آب، برق، گاز و تلفن', /آب|برق|گاز|تلفن|اینترنت|قبض/],
  ['پیامک و نرم‌افزار', /پیامک|نرمافزار|سامانه|اشتراک|هاست|دامنه/],
];
/**
 * The expense account for a title: the store's own expense account of that name, else a standard one by its words,
 * else «سایر هزینه‌ها». Returns the account's name (the books' accounts are matched by name on the server).
 * @param {string} title @param {string[]} accounts the store's active expense account names
 */
export function expenseAccountFor(title, accounts) {
  const t = norm(title);
  const own = accounts.find((a) => norm(a) === t);
  if (own) return own;
  const std = ACCOUNT_WORDS.find(([, re]) => re.test(t));
  return std ? std[0] : 'سایر هزینه‌ها';
}
