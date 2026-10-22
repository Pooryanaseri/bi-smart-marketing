// CSV -> import rows for public.import_batch. Pure (no Next/DB imports) so it is unit-tested.
// RFC 4180: quoted fields, "" escapes, commas/newlines inside quotes, CRLF, UTF-8 BOM.
// Headers may be English or Persian; unknown columns are ignored.

export function parseCsv(text) {
  const rows = [];
  let row = [], field = '', i = 0, quoted = false;
  const s = String(text).replace(/^﻿/, '');
  while (i < s.length) {
    const c = s[i];
    if (quoted) {
      if (c === '"' && s[i + 1] === '"') { field += '"'; i += 2; continue; }
      if (c === '"') { quoted = false; i++; continue; }
      field += c; i++; continue;
    }
    if (c === '"' && field === '') { quoted = true; i++; continue; }
    if (c === ',') { row.push(field); field = ''; i++; continue; }
    if (c === '\r') { i++; continue; }
    if (c === '\n') { row.push(field); rows.push(row); row = []; field = ''; i++; continue; }
    field += c; i++;
  }
  if (quoted) throw new Error('unterminated quoted field');
  if (field !== '' || row.length) { row.push(field); rows.push(row); }
  return rows.filter((r) => r.some((v) => v.trim() !== ''));
}

const ALIASES = {
  code: ['code', 'customer_code', 'کد', 'کد مشتری'],
  first_name: ['first_name', 'نام'],
  last_name: ['last_name', 'نام خانوادگی'],
  phone: ['phone', 'mobile', 'موبایل', 'تلفن', 'شماره تلفن'],
  email: ['email', 'ایمیل'],
  birth_date: ['birth_date', 'تاریخ تولد'],
  city: ['city', 'شهر'],
  region: ['region', 'استان', 'منطقه'],
  marketing_consent: ['marketing_consent', 'رضایت', 'رضایت بازاریابی'],
  consent_sms: ['consent_sms', 'consent_for_sms', 'رضایت پیامک'],
  consent_email: ['consent_email', 'consent_for_email', 'رضایت ایمیل'],
  // first touch (migration 0079): a channel name, or utm source / medium / campaign
  acquisition_channel: ['acquisition_channel', 'کانال جذب', 'منبع آشنایی'],
  acquisition_source: ['acquisition_source', 'utm_source', 'منبع جذب'],
  acquisition_medium: ['acquisition_medium', 'utm_medium'],
  acquisition_campaign: ['acquisition_campaign', 'utm_campaign', 'کمپین جذب'],
  sku: ['sku', 'کد کالا'],
  name: ['name', 'product_name', 'نام کالا'],
  category: ['category', 'دسته', 'دسته‌بندی'],
  cost_price: ['cost_price', 'unit_cost_price', 'بهای تمام‌شده', 'قیمت خرید'],
  sale_price: ['sale_price', 'selling_price', 'قیمت فروش'],
  season: ['season', 'فصل'],
  reorder_point: ['reorder_point', 'نقطه سفارش'],
  target_stock: ['target_stock', 'موجودی هدف'],
  active: ['active', 'فعال'],
  currency: ['currency', 'واحد پول'],
  order_number: ['order_number', 'invoice_number', 'شماره فاکتور'],
  customer_code: ['customer_code', 'کد مشتری فاکتور'],
  status: ['status', 'وضعیت'],
  purchased_at: ['purchased_at', 'date', 'تاریخ خرید'],
  shipping_cost: ['shipping_cost', 'هزینه ارسال'],
  tax_amount: ['tax_amount', 'مالیات'],
  invoice_discount: ['invoice_discount', 'تخفیف فاکتور'],
  total_amount: ['total_amount', 'جمع کل'],
  payment_method: ['payment_method', 'روش پرداخت', 'نوع پرداخت'],
  return_reason: ['return_reason', 'دلیل مرجوعی', 'علت مرجوعی'],
  quantity: ['quantity', 'تعداد'],
  unit_price: ['unit_price', 'قیمت واحد'],
  item_discount: ['item_discount', 'تخفیف ردیف'],
  unit_cost: ['unit_cost', 'بهای واحد'],
};
const lookup = new Map(Object.entries(ALIASES).flatMap(([k, names]) => names.map((n) => [n.toLowerCase().replace(/‌/g, ' ').trim(), k])));
const canon = (h) => lookup.get(String(h).toLowerCase().replace(/‌/g, ' ').trim()) ?? null;

export const MAX_ROWS = 5000;

/** How each header of the file was understood: the field it fills, or null (ignored). For the import preview. */
export function columnMapping(kind, text) {
  const table = parseCsv(text);
  if (!table.length) return [];
  return table[0].map((h) => {
    const f = kind === 'invoices' && canon(h) === 'code' ? 'customer_code' : canon(h);
    return { header: String(h).trim(), field: f };
  });
}

/** CSV text -> { rows, unknownColumns } shaped for import_batch(kind, ...). */
export function csvToImportRows(kind, text) {
  const table = parseCsv(text);
  if (table.length < 2) return { rows: [], unknownColumns: [] };
  // invoices: customer_code may arrive as plain "code"
  const headers = table[0].map((h) => (kind === 'invoices' && canon(h) === 'code' ? 'customer_code' : canon(h)));
  const unknownColumns = table[0].filter((_, i) => headers[i] === null);
  const records = table.slice(1).map((cells) => Object.fromEntries(
    headers.map((h, i) => [h, (cells[i] ?? '').trim()]).filter(([h, v]) => h && v !== '')));
  if (kind !== 'invoices') {
    if (records.length > MAX_ROWS) throw new Error(`at most ${MAX_ROWS} rows per file`);
    return { rows: records, unknownColumns };
  }
  // one CSV line per item; lines of the same order_number form one invoice (first line wins for header fields)
  const byOrder = new Map();
  for (const r of records) {
    const key = r.order_number ?? `__missing_${byOrder.size}`;
    if (!byOrder.has(key)) {
      const head = { ...r };
      for (const k of ['sku', 'quantity', 'unit_price', 'item_discount', 'unit_cost', 'invoice_discount']) delete head[k];
      if (r.invoice_discount) head.discount_amount = r.invoice_discount;
      byOrder.set(key, { ...head, items: [] });
    }
    const item = { sku: r.sku, quantity: r.quantity, unit_price: r.unit_price };
    if (r.item_discount) item.discount_amount = r.item_discount;
    if (r.unit_cost) item.unit_cost = r.unit_cost;
    byOrder.get(key).items.push(item);
  }
  const rows = [...byOrder.values()];
  if (rows.length > MAX_ROWS) throw new Error(`at most ${MAX_ROWS} invoices per file`);
  return { rows, unknownColumns };
}

export const TEMPLATES = {
  customers: 'code,first_name,last_name,phone,email,city,region,consent_sms,consent_email\nC-1001,مینا,کاظمی,09121234567,mina@example.com,تهران,تهران,بله,خیر\n',
  products: 'sku,name,category,cost_price,sale_price,season,reorder_point,target_stock\nP-501,شال پشمی,پوشاک زمستانی,400000,650000,زمستان,5,20\n',
  invoices: 'order_number,customer_code,status,purchased_at,shipping_cost,tax_amount,invoice_discount,sku,quantity,unit_price,item_discount\n' +
    'F-9001,C-1001,completed,2026-09-28 14:30,50000,0,0,P-501,2,650000,0\n',
};
