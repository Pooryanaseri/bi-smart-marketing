// «ثبت فروش با صدا»: speech (or typing) to sale rows (src/lib/voice-sale.mjs).
import { test } from 'node:test';
import assert from 'node:assert/strict';
import { parseVoiceSale } from '../src/lib/voice-sale.mjs';

const P = [
  { id: 'a', name: 'شال نخی طرح‌دار', sale_price: 450000 },
  { id: 'b', name: 'جوراب نخی (بسته سه‌تایی)', sale_price: 110000 },
  { id: 'c', name: 'شلوار جین راسته', sale_price: 1200000 },
  { id: 'd', name: 'تی‌شرت پنبه‌ای', sale_price: 390000 },
  { id: 'e', name: 'کیف دوشی', sale_price: 1150000 },
];

test('number words and digits, several products, the payment', () => {
  const r = parseVoiceSale('دو تا شال نخی و یه جوراب، کارت خوان', P);
  assert.deepEqual(r.items.map((i) => [i.product_id, i.qty]), [['a', 2], ['b', 1]]);
  assert.equal(r.pay, 'pos');
  assert.deepEqual(r.unmatched, []);
  const d = parseVoiceSale('۳ عدد تی شرت پنبه ای و شلوار جین نقدی', P);
  assert.deepEqual(d.items.map((i) => [i.product_id, i.qty]), [['d', 3], ['c', 1]]);
  assert.equal(d.pay, 'cash');
  assert.equal(d.items[1].price, 1200000);
});

test('card-to-card, credit, a phone number; what it cannot match is said back', () => {
  const r = parseVoiceSale('کیف دوشی کارت به کارت شماره ۰۹۱۲ ۳۴۵ ۶۷۸۹', P);
  assert.equal(r.pay, 'bank');
  assert.equal(r.phone, '09123456789');
  assert.deepEqual(r.items.map((i) => i.product_id), ['e']);
  const n = parseVoiceSale('یه کلاه زمستونی و دو تا کیف دوشی نسیه', P);
  assert.equal(n.pay, 'credit');
  assert.deepEqual(n.items.map((i) => [i.product_id, i.qty]), [['e', 2]]);
  assert.deepEqual(n.unmatched, ['یه کلاه زمستونی']);
});

test('the same product twice adds up; nothing said, nothing filled', () => {
  assert.deepEqual(parseVoiceSale('یه شال و دو تا شال نخی', P).items.map((i) => [i.product_id, i.qty]), [['a', 3]]);
  assert.deepEqual(parseVoiceSale('', P), { items: [], pay: null, phone: null, unmatched: [] });
  // two shawls and only «شال» heard: ambiguous, left to the seller rather than guessed
  const two = [...P, { id: 'f', name: 'شال پشمی', sale_price: 600000 }];
  const r = parseVoiceSale('یه شال', [{ id: 'g', name: 'شال نخی', sale_price: 1 }, two[5]]);
  assert.deepEqual([r.items, r.unmatched], [[], ['یه شال']]);
});
