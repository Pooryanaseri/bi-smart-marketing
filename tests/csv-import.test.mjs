// CSV parsing for the import page (no database).
import { test } from 'node:test';
import assert from 'node:assert/strict';
import { csvToImportRows, parseCsv, TEMPLATES } from '../src/modules/ingestion/csv.mjs';

test('RFC 4180: quotes, escaped quotes, commas and newlines in fields, CRLF, BOM', () => {
  const t = '﻿a,b,c\r\n"x, y","say ""hi""","line1\nline2"\r\n\r\n1,2,3';
  assert.deepEqual(parseCsv(t), [['a', 'b', 'c'], ['x, y', 'say "hi"', 'line1\nline2'], ['1', '2', '3']]);
  assert.throws(() => parseCsv('a\n"open'), /unterminated/);
});

test('Persian headers map to import fields; unknown columns are reported, empty cells dropped', () => {
  const { rows, unknownColumns } = csvToImportRows('customers', 'کد,نام,موبایل,رنگ محبوب\nC-1,مینا,۰۹۱۲۱۲۳۴۵۶۷,آبی\nC-2,,,\n');
  assert.deepEqual(rows, [{ code: 'C-1', first_name: 'مینا', phone: '۰۹۱۲۱۲۳۴۵۶۷' }, { code: 'C-2' }]);
  assert.deepEqual(unknownColumns, ['رنگ محبوب']);
});

test('invoice lines with the same order number become one invoice with items', () => {
  const csv = 'شماره فاکتور,code,purchased_at,invoice_discount,sku,quantity,unit_price,item_discount\n' +
    'F-1,C-1,2026-09-28 10:00,5000,P-1,2,100,10\nF-1,C-1,2026-09-28 10:00,5000,P-2,1,50,\nF-2,,2026-09-29,,P-1,1,100,\n';
  const { rows } = csvToImportRows('invoices', csv);
  assert.deepEqual(rows, [
    { order_number: 'F-1', customer_code: 'C-1', purchased_at: '2026-09-28 10:00', discount_amount: '5000',
      items: [{ sku: 'P-1', quantity: '2', unit_price: '100', discount_amount: '10' }, { sku: 'P-2', quantity: '1', unit_price: '50' }] },
    { order_number: 'F-2', purchased_at: '2026-09-29', items: [{ sku: 'P-1', quantity: '1', unit_price: '100' }] },
  ]);
});

test('every template parses into at least one row with its key column', () => {
  assert.equal(csvToImportRows('customers', TEMPLATES.customers).rows[0].code, 'C-1001');
  assert.equal(csvToImportRows('products', TEMPLATES.products).rows[0].sku, 'P-501');
  assert.equal(csvToImportRows('invoices', TEMPLATES.invoices).rows[0].items.length, 1);
  const pm = csvToImportRows('invoices', 'شماره فاکتور,روش پرداخت,کد کالا,تعداد,قیمت واحد\nF-1,پرداخت در محل,P-1,1,1000\nF-1,پرداخت در محل,P-2,1,2000\n').rows;
  assert.equal(pm.length, 1);
  assert.equal(pm[0].payment_method, 'پرداخت در محل', 'payment method is an order field, not an item field');
  assert.ok(!('payment_method' in pm[0].items[0]));
});
