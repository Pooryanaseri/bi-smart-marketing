// A failed form shows a Persian notice on the same page, never the framework's error screen (src/lib/flash.ts).
import { test } from 'node:test';
import assert from 'node:assert/strict';
import { readFileSync } from 'node:fs';
import { backPathFrom, decodeFlash, encodeFlash, flashMessage, GENERIC_FAILURE } from '../src/lib/flash-message.mjs';
import { parseAmount } from '../src/modules/wallet/index.ts';

test('the notice: our own Persian messages pass, anything technical becomes one fixed sentence', () => {
  assert.equal(flashMessage(new Error('برای رد کمپین دلیل لازم است.')), 'برای رد کمپین دلیل لازم است.');
  assert.equal(flashMessage(Object.assign(new Error('مانده کافی نیست'), { code: 'P0001', routine: 'exec_stmt_raise' })), 'مانده کافی نیست');
  assert.equal(flashMessage(Object.assign(new Error('permission denied for table x'), { code: '42501' })), 'اجازه این کار را ندارید.');
  // a native database error (names a column or a value), an English raise, a programming error, a non-error
  assert.equal(flashMessage(Object.assign(new Error('numeric field overflow'), { code: '22003' })), GENERIC_FAILURE);
  assert.equal(flashMessage(Object.assign(new Error('seller mismatch'), { code: 'P0001', routine: 'exec_stmt_raise' })), GENERIC_FAILURE);
  assert.equal(flashMessage(new TypeError('خواندن ناممکن')), GENERIC_FAILURE);
  assert.equal(flashMessage(new Error('connect ECONNREFUSED')), GENERIC_FAILURE);
  assert.equal(flashMessage('x'), GENERIC_FAILURE);
  assert.equal(flashMessage(null), GENERIC_FAILURE);
});

test('the cookie carries id and text; a damaged value shows nothing', () => {
  const raw = encodeFlash('قیمت باید عدد صحیح مثبت (تومان) باشد.', 'abc123');
  assert.deepEqual(decodeFlash(raw), { id: 'abc123', message: 'قیمت باید عدد صحیح مثبت (تومان) باشد.' });
  assert.equal(decodeFlash(encodeFlash('ث'.repeat(5000), 'i')).message.length, 300);
  for (const bad of [undefined, null, '', 'noid', '.x', 'id.', 'id.%E0%A4%A']) assert.equal(decodeFlash(bad), null, String(bad));
});

test('going back: only to a page of this host, path and query only', () => {
  assert.equal(backPathFrom('http://shop.test/customers/1?tab=x#h', 'shop.test'), '/customers/1?tab=x');
  assert.equal(backPathFrom('https://evil.test/phish', 'shop.test'), '/');
  assert.equal(backPathFrom('http://shop.test//evil.test/x', 'shop.test'), '/');
  assert.equal(backPathFrom('javascript:alert(1)', 'shop.test'), '/');
  assert.equal(backPathFrom('not a url', 'shop.test'), '/');
  assert.equal(backPathFrom(null, 'shop.test'), '/');
  assert.equal(backPathFrom('http://shop.test/x', null), '/');
});

test('amounts: Persian digits and separators read; more than 14 digits (numeric(14) would overflow) do not', () => {
  assert.equal(parseAmount('۱۲۰٬۰۰۰'), 120000);
  assert.equal(parseAmount(' 120,000 '), 120000);
  assert.equal(parseAmount('99999999999999'), 99999999999999);
  assert.equal(parseAmount('00099999999999999'), 99999999999999);
  for (const bad of ['99999999999999999999', '100000000000000', '-5', '1.5', 'abc', '']) assert.ok(Number.isNaN(parseAmount(bad)), bad);
});

test('every form action is wrapped, so no failure reaches the error screen', () => {
  for (const f of ['app/actions.ts', 'app/import/actions.ts', 'app/login/actions.ts']) {
    const exported = readFileSync(new URL(`../${f}`, import.meta.url), 'utf8').split('\n').filter((l) => /^export async function \w+/.test(l));
    assert.ok(exported.length > 0, f);
    for (const l of exported) {
      if (/function previewCsvAction\(/.test(l)) continue;     // returns its error to the wizard instead
      assert.match(l, /return guarded\(\(\) => \w+_\(/, `${f}: ${l.slice(0, 80)}`);
    }
  }
});
