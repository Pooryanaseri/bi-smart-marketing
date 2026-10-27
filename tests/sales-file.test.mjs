// An accounting software's sales file -> the app's imports: .xlsx read without third-party code, headers found by
// name, Jalali dates, Persian digits, rial -> toman, returns and total rows skipped with a count.
import { test } from 'node:test';
import assert from 'node:assert/strict';
import { crc32, deflateRawSync } from 'node:zlib';
import { readSheet } from '../src/lib/sheet.mjs';
import { detectColumns, parseDate, parseNumber, toImports, toLines } from '../src/lib/sales-file.mjs';

/** A minimal .xlsx: shared strings and one sheet (deflated), as Excel writes it. */
function xlsx(rows) {
  const strings = [], idx = new Map();
  const si = (s) => { if (!idx.has(s)) { idx.set(s, strings.length); strings.push(s); } return idx.get(s); };
  const esc = (s) => s.replace(/&/g, '&amp;').replace(/</g, '&lt;');
  const col = (i) => String.fromCharCode(65 + i);
  const sheet = `<?xml version="1.0"?><worksheet><sheetData>${rows.map((r, ri) => `<row r="${ri + 1}">${r.map((v, ci) => (
    typeof v === 'number' ? `<c r="${col(ci)}${ri + 1}"><v>${v}</v></c>` : `<c r="${col(ci)}${ri + 1}" t="s"><v>${si(v)}</v></c>`)).join('')}</row>`).join('')}</sheetData></worksheet>`;
  const sst = `<?xml version="1.0"?><sst>${strings.map((s) => `<si><t>${esc(s)}</t></si>`).join('')}</sst>`;
  const files = [['xl/workbook.xml', '<workbook><sheets><sheet name="فروش" sheetId="1" r:id="rId1"/></sheets></workbook>'],
    ['xl/_rels/workbook.xml.rels', '<Relationships><Relationship Id="rId1" Target="worksheets/sheet1.xml"/></Relationships>'],
    ['xl/sharedStrings.xml', sst], ['xl/worksheets/sheet1.xml', sheet]];
  const locals = [], centrals = [];
  let off = 0;
  for (const [name, text] of files) {
    const raw = Buffer.from(text), data = deflateRawSync(raw), nb = Buffer.from(name);
    const h = Buffer.alloc(30); h.writeUInt32LE(0x04034b50, 0); h.writeUInt16LE(20, 4); h.writeUInt16LE(8, 8);
    h.writeUInt32LE(crc32(raw), 14); h.writeUInt32LE(data.length, 18); h.writeUInt32LE(raw.length, 22); h.writeUInt16LE(nb.length, 26);
    const c = Buffer.alloc(46); c.writeUInt32LE(0x02014b50, 0); c.writeUInt16LE(20, 6); c.writeUInt16LE(8, 10);
    c.writeUInt32LE(crc32(raw), 16); c.writeUInt32LE(data.length, 20); c.writeUInt32LE(raw.length, 24); c.writeUInt16LE(nb.length, 28); c.writeUInt32LE(off, 42);
    locals.push(h, nb, data); centrals.push(c, nb);
    off += 30 + nb.length + data.length;
  }
  const cd = Buffer.concat(centrals);
  const e = Buffer.alloc(22); e.writeUInt32LE(0x06054b50, 0); e.writeUInt16LE(files.length, 8); e.writeUInt16LE(files.length, 10);
  e.writeUInt32LE(cd.length, 12); e.writeUInt32LE(off, 16);
  return Buffer.concat([...locals, cd, e]);
}

const SHEET = [
  ['گزارش فروش کالا به تفکیک فاکتور'],                                    // a title row before the headers
  ['ش فاکتور', 'تاریخ فاکتور', 'نام طرف حساب', 'تلفن همراه', 'کد کالا', 'شرح کالا', 'مقدار', 'فی', 'مبلغ کل', 'تخفیف'],
  ['۱۰۱', '۱۴۰۳/۰۵/۱۲', 'سارا احمدی', '۰۹۱۲۱۲۳۴۵۶۷', 'P-1', 'شال نخی', '2', '1,500,000', '3,000,000', '0'],
  ['101', '1403/05/12', 'سارا احمدی', '09121234567', '', 'جوراب', 1, 400000, 400000, 50000],
  ['102', '1403-5-20', 'مشتری نقدی', '', 'P-1', 'شال نخی', 1, 1500000, 1500000, 0],
  ['103', '1403/05/21', 'رضا کریمی', '', 'P-1', 'شال نخی', '-1', 1500000, '-1,500,000', 0],   // a return
  ['', '', '', '', '', 'جمع', '', '', '4,900,000', ''],                                         // a total row
];

test('xlsx: header found under a title row; Jalali dates, Persian digits, rial -> toman; returns and totals skipped', () => {
  const rows = readSheet(xlsx(SHEET), 'sales.xlsx');
  const cols = detectColumns(rows);
  assert.equal(cols.headerRow, 1);
  for (const f of ['invoice', 'date', 'customer', 'phone', 'sku', 'product', 'quantity', 'unit_price', 'line_total', 'discount']) assert.ok(f in cols.map, f);
  const { lines, skipped } = toLines(rows, cols, { unit: 'rial' });
  assert.equal(lines.length, 3);
  assert.deepEqual(skipped, { no_date: 0, no_product: 0, no_amount: 0, returns: 1, totals: 1 });
  assert.equal(lines[0].date, '2024-08-02');
  assert.equal(lines[0].unitPrice, 150000, 'rial -> toman');
  assert.equal(lines[0].phone, '09121234567');
  assert.equal(lines[1].discount, 5000);
  assert.match(lines[1].sku, /^N-[0-9A-F]{10}$/, 'a code from the name when the file has none');

  const imp = toImports(lines, { marginPct: 40 });
  assert.equal(imp.invoices.length, 2);
  assert.equal(imp.invoices.find((i) => i.order_number === 'F-101').items.length, 2);
  assert.equal(imp.customers.length, 1, 'walk-in («مشتری نقدی») is not a customer');
  assert.equal(imp.customers[0].code, 'M-09121234567');
  assert.equal(imp.estimatedCost, 2, 'no purchase price in the file: both from the stated margin');
  assert.equal(imp.products.find((p) => p.sku === 'P-1').cost_price, 90000);
});

test('csv and the small parsers', () => {
  const rows = readSheet(Buffer.from('تاریخ,کالا,تعداد,قیمت واحد\n2024-08-02,دستمال,3,"12,000"\n'), 'a.csv');
  const { lines } = toLines(rows, detectColumns(rows), { unit: 'toman' });
  assert.deepEqual([lines[0].quantity, lines[0].unitPrice, lines[0].date], [3, 12000, '2024-08-02']);
  assert.equal(parseNumber('(۱۲٬۵۰۰)'), -12500);
  assert.equal(parseNumber('2,000-'), -2000);
  assert.equal(parseDate('14030512'), '2024-08-02');
  assert.equal(parseDate('45506'), '2024-08-02', 'Excel serial');
  assert.equal(parseDate('1403/13/01'), null);
  assert.throws(() => readSheet(Buffer.from([0xd0, 0xcf, 0x11, 0xe0, 0, 0, 0, 0]), 'old.xls'), /old_xls/);
});

test('the converted file goes through the usual imports: products, customers, then invoices (rolled back)', async () => {
  const { client, asClaims, ownerOf } = await import('./helpers.mjs');
  const { seedUuid } = await import('../scripts/seed.mjs');
  const A = seedUuid('seller:negarin');
  const db = client(); await db.connect();
  try {
    const rows = readSheet(xlsx(SHEET), 'sales.xlsx');
    const imp = toImports(toLines(rows, detectColumns(rows), { unit: 'rial' }).lines, { marginPct: 40 });
    await asClaims(db, ownerOf(A), async () => {
      const run = async (kind, r) => (await db.query('SELECT public.import_batch($1, $2, $3::jsonb) AS r', [kind, `t-sales-${kind}`, JSON.stringify(r)])).rows[0].r;
      const p = await run('products', imp.products);
      const c = await run('customers', imp.customers);
      const i = await run('invoices', imp.invoices);
      assert.equal(p.rejected + c.rejected + i.rejected, 0, JSON.stringify({ p, c, i }));
      assert.equal(i.inserted, 2);
      const inv = (await db.query("SELECT i.total_amount, cu.phone_norm FROM public.invoices i LEFT JOIN public.customers cu ON cu.id = i.customer_id WHERE i.order_number = 'F-101'")).rows[0];
      assert.equal(Number(inv.total_amount), 150000 * 2 + 40000 - 5000);
      assert.equal(inv.phone_norm, '+989121234567');
    });
  } finally { await db.end(); }
});
