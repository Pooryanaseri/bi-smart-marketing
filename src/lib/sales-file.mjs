// A sales file as accounting software exports it (Hesabfa, Sepidar, Hamkaran, Mahak, Holoo… or any sheet with one row
// per sold line) -> clean sale lines, then the app's three imports (products, customers, invoices). Pure and tested.
// Headers are found by name (Persian or English, many spellings), dates may be Jalali, Gregorian or Excel serials,
// digits Persian or Arabic, amounts in rial or toman (the owner says which). Nothing is guessed silently: every
// skipped row is counted with its reason.
import { createHash } from 'node:crypto';
import { jalaliToIso } from './jalali.mjs';

export { FIELDS, FIELD_FA } from './sales-fields.mjs';

// spellings seen in Iranian accounting exports and hand-made sheets (normalized: no spaces/ZWNJ, Persian ی/ک, lower case)
const SYN = {
  date: ['تاریخ', 'تاریخفاکتور', 'تاریخفروش', 'تاریخسند', 'تاریخصدور', 'date', 'invoicedate', 'orderdate', 'purchasedat'],
  invoice: ['شمارهفاکتور', 'شفاکتور', 'شمارهفاکتورفروش', 'فاکتور', 'شمارهسند', 'شمارهسفارش', 'شماره', 'invoice', 'invoiceno', 'invoicenumber', 'order', 'orderid', 'ordernumber'],
  customer: ['ناممشتری', 'مشتری', 'طرفحساب', 'نامطرفحساب', 'خریدار', 'نامخریدار', 'شخص', 'نامشخص', 'customer', 'customername', 'buyer'],
  customer_code: ['کدمشتری', 'کدطرفحساب', 'کدشخص', 'کدخریدار', 'customercode', 'customerid'],
  phone: ['موبایل', 'تلفنهمراه', 'شمارههمراه', 'همراه', 'تلفن', 'شمارهتلفن', 'شمارهتماس', 'mobile', 'phone', 'tel'],
  product: ['نامکالا', 'کالا', 'شرحکالا', 'شرح', 'نامکالاخدمات', 'کالاخدمات', 'شرحکالاخدمات', 'نامکالاوخدمات', 'محصول', 'ناممحصول', 'عنوانکالا', 'product', 'productname', 'item', 'itemname', 'description'],
  sku: ['کدکالا', 'کدمحصول', 'کد', 'بارکد', 'sku', 'productcode', 'itemcode', 'barcode'],
  quantity: ['تعداد', 'مقدار', 'تعدادمقدار', 'تعدادفروش', 'qty', 'quantity', 'count'],
  unit_price: ['فی', 'قیمتواحد', 'فیواحد', 'مبلغواحد', 'فیفروش', 'قیمتفروش', 'unitprice', 'price'],
  line_total: ['مبلغکل', 'جمع', 'جمعکل', 'مبلغ', 'مبلغناخالص', 'مبلغخالص', 'مبلغکلردیف', 'جمعمبلغ', 'مبلغفروش', 'total', 'linetotal', 'amount'],
  discount: ['تخفیف', 'مبلغتخفیف', 'تخفیفردیف', 'discount'],
  cost: ['قیمتخرید', 'فیخرید', 'بهایتمامشده', 'بهایتمامشدهواحد', 'قیمتتمامشده', 'cost', 'unitcost', 'costprice'],
  category: ['گروهکالا', 'گروه', 'دسته', 'دستهبندی', 'گروهمحصول', 'category', 'group'],
};
const norm = (h) => String(h ?? '').replace(/[يى]/g, 'ی').replace(/ك/g, 'ک').replace(/[\s‌‏‎_\-./()]+/g, '').toLowerCase();
const LOOK = new Map(Object.entries(SYN).flatMap(([f, ns]) => ns.map((n) => [n, f])));
const latin = (v) => String(v ?? '').replace(/[۰-۹]/g, (d) => String('۰۱۲۳۴۵۶۷۸۹'.indexOf(d))).replace(/[٠-٩]/g, (d) => String('٠١٢٣٤٥٦٧٨٩'.indexOf(d)));

/** The header row (the one, in the first 15, that names the most fields) and which column fills which field. */
export function detectColumns(rows) {
  let best = { row: -1, map: {}, hits: 0 };
  for (let r = 0; r < Math.min(rows.length, 15); r++) {
    const map = {};
    rows[r].forEach((h, i) => { const f = LOOK.get(norm(h)); if (f && map[f] === undefined) map[f] = i; });
    const hits = Object.keys(map).length;
    if (hits > best.hits) best = { row: r, map, hits };
  }
  return { headerRow: best.row, map: best.map, headers: best.row >= 0 ? rows[best.row].map((h) => String(h ?? '').trim()) : [] };
}

/** An amount: Persian digits, thousands separators, a trailing minus or brackets for negatives. */
export function parseNumber(v) {
  let s = latin(v).trim().replace(/[,٬،\s]/g, '').replace(/ریال|تومان|rial|toman/gi, '');
  let neg = false;
  if (/^\(.*\)$/.test(s)) { neg = true; s = s.slice(1, -1); }
  if (/-$/.test(s)) { neg = true; s = s.slice(0, -1); }
  if (s.startsWith('-')) { neg = true; s = s.slice(1); }
  s = s.replace(/٫/g, '.');
  if (!/^\d+(\.\d+)?$/.test(s)) return null;
  return neg ? -Number(s) : Number(s);
}

/** A date: 1403/05/12 or 1403-5-12 or 14030512 (Jalali), 2024-08-02 or 2024/08/02 (Gregorian), or an Excel serial. */
export function parseDate(v) {
  const s = latin(v).trim().split(/[\sT]/)[0];
  let m = /^(\d{4})[/-](\d{1,2})[/-](\d{1,2})$/.exec(s) ?? /^(\d{4})(\d{2})(\d{2})$/.exec(s);
  if (m) {
    const [y, mo, d] = [Number(m[1]), Number(m[2]), Number(m[3])];
    if (mo < 1 || mo > 12 || d < 1 || d > 31) return null;
    if (y >= 1300 && y < 1500) return jalaliToIso(y, mo, d);
    if (y >= 1900 && y < 2200) return `${m[1]}-${String(mo).padStart(2, '0')}-${String(d).padStart(2, '0')}`;
    return null;
  }
  m = /^(\d{1,2})[/-](\d{1,2})[/-](\d{4})$/.exec(s);                // 02/08/2024 (day first)
  if (m && Number(m[3]) >= 1900) return `${m[3]}-${m[2].padStart(2, '0')}-${m[1].padStart(2, '0')}`;
  const n = Number(s);
  if (Number.isFinite(n) && n > 20000 && n < 80000) {              // Excel serial (1900 system)
    return new Date(Date.UTC(1899, 11, 30) + Math.round(n) * 86400000).toISOString().slice(0, 10);
  }
  return null;
}

const hash = (s) => createHash('sha256').update(s).digest('hex').slice(0, 10).toUpperCase();
const phoneOf = (v) => {
  const d = latin(v).replace(/[^0-9+]/g, '');
  if (/^09\d{9}$/.test(d)) return d;
  if (/^\+989\d{9}$/.test(d)) return `0${d.slice(3)}`;
  if (/^989\d{9}$/.test(d)) return `0${d.slice(2)}`;
  if (/^9\d{9}$/.test(d)) return `0${d}`;
  return null;
};

/**
 * Rows + a column map -> clean sale lines (amounts in toman) and what was skipped and why.
 * @param {string[][]} rows  @param {{ headerRow: number, map: Record<string, number> }} cols  @param {{ unit: 'rial'|'toman' }} o
 */
export function toLines(rows, cols, { unit = 'rial' } = {}) {
  const k = unit === 'rial' ? 0.1 : 1;
  const get = (row, f) => (cols.map[f] === undefined ? '' : String(row[cols.map[f]] ?? '').trim());
  const lines = [], skipped = { no_date: 0, no_product: 0, no_amount: 0, returns: 0, totals: 0 };
  for (const row of rows.slice(cols.headerRow + 1)) {
    const productName = get(row, 'product'), sku = get(row, 'sku');
    const date = parseDate(get(row, 'date'));
    // a total or subtotal line: no date, and «جمع» somewhere (often in the product column)
    if (!date && /جمع|مجموع|total/i.test(row.join(' '))) { skipped.totals++; continue; }
    if (!productName && !sku) { skipped.no_product++; continue; }
    if (!date) { skipped.no_date++; continue; }
    const qty = parseNumber(get(row, 'quantity')) ?? 1;
    const unitRaw = parseNumber(get(row, 'unit_price')), totalRaw = parseNumber(get(row, 'line_total'));
    const discount = Math.max(0, (parseNumber(get(row, 'discount')) ?? 0) * k);
    if (qty < 0 || (totalRaw ?? 0) < 0 || /برگشت|مرجوع/.test(row.join(' '))) { skipped.returns++; continue; }
    const price = unitRaw !== null ? unitRaw * k : totalRaw !== null && qty > 0 ? ((totalRaw * k) + discount) / qty : null;
    if (price === null || !(price > 0) || !(qty > 0)) { skipped.no_amount++; continue; }
    const costRaw = parseNumber(get(row, 'cost'));
    const name = productName || sku;
    lines.push({
      date, invoice: get(row, 'invoice') || null,
      customer: get(row, 'customer') || null, customerCode: get(row, 'customer_code') || null, phone: phoneOf(get(row, 'phone')),
      sku: sku ? latin(sku).toUpperCase().slice(0, 60) : `N-${hash(norm(name))}`, product: name.slice(0, 120),
      quantity: Math.round(qty), unitPrice: Math.round(price), discount: Math.round(discount),
      cost: costRaw !== null && costRaw >= 0 ? Math.round(costRaw * k) : null, category: get(row, 'category') || null,
    });
  }
  return { lines, skipped };
}

/** Who bought: the customer code, else the mobile, else a stable code from the name; none for walk-in sales. */
export function customerKey(l) {
  if (l.customerCode) return latin(l.customerCode).slice(0, 60);
  if (l.phone) return `M-${l.phone}`;
  if (l.customer && !/^(نقدی|مشتری نقدی|متفرقه|عمومی|مشتری عمومی|-)$/.test(l.customer.trim())) return `N-${hash(norm(l.customer))}`;
  return null;
}

/**
 * Clean lines -> the app's imports. A product without a purchase price in the file gets one from the owner's stated
 * margin (estimated: cost = price x (1 - margin)); the preview says how many.
 */
export function toImports(lines, { marginPct = 30 } = {}) {
  const products = new Map(), customers = new Map(), invoices = new Map();
  let estimated = 0;
  for (const l of lines) {
    const p = products.get(l.sku) ?? { sku: l.sku, name: l.product, category: l.category ?? undefined, sale_price: l.unitPrice, cost_price: l.cost, last: '' };
    if (l.date >= p.last) { p.sale_price = l.unitPrice; p.last = l.date; }
    if (l.cost !== null) p.cost_price = l.cost;
    products.set(l.sku, p);
    const ck = customerKey(l);
    if (ck && !customers.has(ck)) {
      const full = (l.customer ?? '').trim();
      customers.set(ck, { code: ck, first_name: full || undefined, phone: l.phone ?? undefined });
    }
    const ik = l.invoice ? `F-${latin(l.invoice)}` : `D-${l.date}-${ck ?? 'walkin'}`;
    const inv = invoices.get(ik) ?? { order_number: ik.slice(0, 60), customer_code: ck ?? undefined, status: 'completed', purchased_at: `${l.date} 12:00`, currency: 'IRT', items: [] };
    inv.items.push({ sku: l.sku, quantity: l.quantity, unit_price: l.unitPrice, ...(l.discount ? { discount_amount: l.discount } : {}), ...(l.cost !== null ? { unit_cost: l.cost } : {}) });
    invoices.set(ik, inv);
  }
  const productRows = [...products.values()].map(({ last: _l, ...p }) => {
    if (p.cost_price === null || p.cost_price === undefined) { estimated++; p.cost_price = Math.round(p.sale_price * (1 - marginPct / 100)); }
    return { ...p, currency: 'IRT' };
  });
  return { products: productRows, customers: [...customers.values()], invoices: [...invoices.values()], estimatedCost: estimated };
}
