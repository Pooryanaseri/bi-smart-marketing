// lib/receipt-text.mjs: a printed receipt read into a draft sale; nothing guessed silently.
import { test } from 'node:test';
import assert from 'node:assert/strict';
import { parseReceiptText } from '../src/lib/receipt-text.mjs';

const P = [{ id: 'shawl', name: 'شال نخی طرح‌دار', sale_price: 260000 }, { id: 'glove', name: 'دستکش چرمی', sale_price: 450000 },
  { id: 'sock', name: 'جوراب نخی (بسته سه‌تایی)', sale_price: 110000 }];

test('a receipt in rial, with header and footer: items at the receipt\'s own prices, the total in toman, «جور است»', () => {
  const r = parseReceiptText(`پوشاک نگارین
شماره فاکتور: ۱۲۴۵   تاریخ: ۱۴۰۵/۰۸/۱۷  ساعت ۱۸:۲۲
شال نخی طرح دار   ۲   ۲,۶۰۰,۰۰۰   ۵,۲۰۰,۰۰۰
دستکش چرمی  1  4,500,000  4,500,000
جمع کل: ۹,۷۰۰,۰۰۰ ریال
پرداخت: کارتخوان
مشتری: ۰۹۱۲۱۲۳۴۵۶۷
سپاس از خرید شما`, P);
  assert.deepEqual(r.items.map((i) => [i.product_id, i.qty, i.price, i.price_from_list]), [['shawl', 2, 260000, false], ['glove', 1, 450000, false]]);
  assert.equal(r.total, 970000);
  assert.equal(r.rial, true);
  assert.equal(r.matches, true);
  assert.equal(r.pay, 'pos');
  assert.equal(r.phone, '09121234567');
  assert.deepEqual(r.unmatched, []);
});

test('toman with a discount; a line naming no product is listed, not guessed; a price nowhere near the list is flagged', () => {
  const r = parseReceiptText(`جوراب نخی 3 330,000
کلاه بافتنی 1 150,000
دستکش چرمی 1 9
تخفیف 30,000
مبلغ قابل پرداخت 750,000 تومان
نقد`, P);
  assert.deepEqual(r.items.map((i) => [i.product_id, i.qty, i.price]), [['sock', 3, 110000], ['glove', 1, 450000]]);
  assert.equal(r.items[1].price_from_list, true, 'no amount on the line: the list price, said');
  assert.deepEqual(r.unmatched, ['کلاه بافتنی 1 150,000']);
  assert.equal(r.discount, 30000);
  assert.equal(r.total, 750000);
  assert.equal(r.matches, true);
  assert.equal(r.pay, 'cash');
});

test('lines that do not add up to the total are never «جور»; no total, no match; nothing readable, nothing drafted', () => {
  assert.equal(parseReceiptText('شال نخی 1 260000\nجمع کل 900000', P).matches, false);
  assert.equal(parseReceiptText('شال نخی 1 260000', P).matches, false);
  const empty = parseReceiptText('خوش آمدید\n\n', P);
  assert.deepEqual([empty.items.length, empty.total, empty.matches], [0, null, false]);
});

test('a printer that gets Persian in visual order: each line turned back, the reading that finds products wins', async () => {
  const { parseReceiptBest, visualToLogical } = await import('../src/lib/receipt-text.mjs');
  assert.equal(visualToLogical('2600000 2 یخن لاش'), 'شال نخی 2 2600000');
  const printed = ['2600000 2 یخن لاش', 'ریال 2600000 :لک عمج'].join('\n');
  const r = parseReceiptBest(printed, P);
  assert.equal(r.visual, true);
  assert.deepEqual(r.items.map((i) => [i.product_id, i.qty]), [['shawl', 2]]);
  assert.equal(r.total, 260000, 'the total line read too (in rial)');
});

test('the agent: printer commands removed, Persian read from UTF-8 or Windows-1256, a picture-only receipt said so', async () => {
  const { decodeReceipt } = await import('../public/kimia-printer-agent.mjs');
  const cp1256 = new Map([...Array(256).keys()].map((b) => [new TextDecoder('windows-1256').decode(Uint8Array.of(b)), b]));
  const enc = (s) => [...s].map((ch) => cp1256.get(ch) ?? 0x3f);
  const job = Uint8Array.from([0x1b, 0x40, 0x1b, 0x74, 0x16, 0x1b, 0x61, 0x01, ...enc('شال 2 520000'), 0x0a, 0x1d, 0x21, 0x11, ...enc('جمع کل 520000'), 0x0a, 0x1d, 0x56, 0x42, 0x00]);
  const r = decodeReceipt(job);
  assert.equal(r.text.replace(/ي/g, 'ی'), 'شال 2 520000\nجمع کل 520000');
  assert.equal(r.image_only, false);
  const u = decodeReceipt(Uint8Array.from([0x1b, 0x40, ...new TextEncoder().encode('دستکش چرمی 1 450000\n')]));
  assert.equal(u.text, 'دستکش چرمی 1 450000');
  const pic = decodeReceipt(Uint8Array.from([0x1b, 0x40, 0x1d, 0x76, 0x30, 0x00, 0x02, 0x00, 0x02, 0x00, 0xff, 0xff, 0xff, 0xff, 0x1d, 0x56, 0x00]));
  assert.deepEqual([pic.image_only, pic.text], [true, '']);
});

test('a long number on the receipt (tracking code, print time) is never taken for the customer\'s mobile', async () => {
  const { parseReceiptText: parse } = await import('../src/lib/receipt-text.mjs');
  assert.equal(parse('کد رهگیری 1762594114130755\nشال نخی 1 260000\nجمع کل 260000', P).phone, null);
  assert.equal(parse('شال نخی 1 260000\nموبایل: 0912 123 4567', P).phone, '09121234567');
  assert.equal(parse('شال نخی 1 260000\nمشتری +989121234567', P).phone, '09121234567');
});
