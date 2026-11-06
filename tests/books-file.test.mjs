// lib/books-file.mjs: purchases and expenses from an accounting export -> documents for the books, nothing guessed.
import { test } from 'node:test';
import assert from 'node:assert/strict';
import { detectBookColumns, expenseAccountFor, guessKind, toExpenses, toPurchases } from '../src/lib/books-file.mjs';

// a typical export: a title line, the header, Jalali dates, Persian digits, rial, a return line and a total line
const PURCHASES = [
  ['گزارش خرید کالا به تفکیک فاکتور'],
  ['ردیف', 'تاریخ', 'شماره فاکتور', 'طرف حساب', 'کد کالا', 'شرح کالا', 'تعداد', 'فی', 'تخفیف', 'مالیات و عوارض', 'مبلغ کل'],
  ['۱', '۱۴۰۵/۰۷/۰۲', '۱۰۱', 'پخش البرز', 'A-1', 'شیر', '۱۰', '۲۰۰٬۰۰۰', '۱۰۰٬۰۰۰', '۱۸۰٬۰۰۰', '۱٬۹۰۰٬۰۰۰'],
  ['۲', '۱۴۰۵/۰۷/۰۲', '۱۰۱', 'پخش البرز', '', 'ماست ۲ کیلویی', '۵', '۵۰۰٬۰۰۰', '', '', '۲٬۵۰۰٬۰۰۰'],
  ['۳', '۱۴۰۵/۰۷/۱۰', '', 'نان آوران', 'B-7', 'نان', '20', '', '', '', '400000'],
  ['۴', '۱۴۰۵/۰۷/۱۱', '۱۰۲', 'پخش البرز', 'A-1', 'برگشت از خرید شیر', '-2', '200000', '', '', '-400000'],
  ['', '', '', '', '', 'جمع', '', '', '', '', '4,400,000'],
];

test('purchases: columns found by name, rows grouped per invoice and supplier, rial to toman, discount in the cost', () => {
  assert.equal(guessKind(PURCHASES), 'purchase');
  const cols = detectBookColumns(PURCHASES, 'purchase');
  assert.equal(cols.headerRow, 1);
  assert.equal(cols.map.supplier, 3);
  const { purchases, skipped } = toPurchases(PURCHASES, cols, { unit: 'rial' });
  assert.deepEqual(skipped, { totals: 1, no_date: 0, no_product: 0, no_amount: 0, returns: 1, before: 0 });
  assert.equal(purchases.length, 2);
  const a = purchases.find((d) => d.reference === '101');
  assert.equal(a.date, '2026-09-24');
  assert.equal(a.tax, 18000);
  assert.deepEqual(a.items[0], { sku: 'A-1', name: 'شیر', quantity: 10, unit_cost: 19000 }, '(10 x 20,000 - 10,000) / 10, toman');
  assert.match(a.items[1].sku, /^N-[0-9A-F]{10}$/, 'no code: a stable code from the name, as the sales file makes it');
  const b = purchases.find((d) => d.supplier === 'نان آوران');
  assert.deepEqual(b.items[0], { sku: 'B-7', name: 'نان', quantity: 20, unit_cost: 2000 }, 'unit cost from the line total');
  assert.notEqual(a.key, b.key);
  assert.deepEqual(toPurchases(PURCHASES, cols).purchases.map((d) => d.key), purchases.map((d) => d.key), 'the same file, the same keys');
  assert.equal(toPurchases(PURCHASES, cols, { from: '2026-10-01' }).purchases.length, 1, 'rows before «from» are left out');
});

const EXPENSES = [
  ['تاریخ', 'سرفصل هزینه', 'شرح', 'مبلغ'],
  ['1405/07/01', 'اجاره مغازه', 'مهر', '۸۰٬۰۰۰٬۰۰۰'],
  ['1405/07/05', 'قبض برق', '', '۳٬۰۰۰٬۰۰۰'],
  ['1405/07/05', 'قبض برق', '', '۳٬۰۰۰٬۰۰۰'],
  ['1405/07/08', 'حقوق فروشنده', '', '۱۵۰٬۰۰۰٬۰۰۰'],
  ['1405/07/09', 'خرید گل برای ویترین', '', '۵۰۰٬۰۰۰'],
  ['', 'جمع', '', '۲۳۶٬۵۰۰٬۰۰۰'],
];

test('expenses: two equal rows are two expenses, each with its own stable key; titles go to the standard accounts', () => {
  assert.equal(guessKind(EXPENSES), 'expense');
  const cols = detectBookColumns(EXPENSES, 'expense');
  const { expenses, skipped } = toExpenses(EXPENSES, cols, { unit: 'rial' });
  assert.equal(skipped.totals, 1);
  assert.equal(expenses.length, 5);
  assert.equal(expenses[0].amount, 8_000_000);
  assert.notEqual(expenses[1].key, expenses[2].key, 'the same bill twice is two expenses');
  assert.deepEqual(toExpenses(EXPENSES, cols, { unit: 'rial' }).expenses.map((x) => x.key), expenses.map((x) => x.key));
  const accounts = ['اجاره', 'حقوق و دستمزد', 'آب، برق، گاز و تلفن', 'سایر هزینه‌ها'];
  assert.deepEqual(expenses.map((x) => expenseAccountFor(x.title, accounts)),
    ['اجاره', 'آب، برق، گاز و تلفن', 'آب، برق، گاز و تلفن', 'حقوق و دستمزد', 'سایر هزینه‌ها']);
  assert.equal(expenseAccountFor('ویترین', ['ویترین']), 'ویترین', 'the store\'s own account of that name first');
});
