// One digit conversion for every typed or spoken number (src/lib/digits.mjs).
import { test } from 'node:test';
import assert from 'node:assert/strict';
import { toLatinDigits } from '../src/lib/digits.mjs';

test('Persian and Arabic-Indic digits to Latin; the rest untouched', () => {
  assert.equal(toLatinDigits('۰۱۲۳۴۵۶۷۸۹'), '0123456789');
  assert.equal(toLatinDigits('٠١٢٣٤٥٦٧٨٩'), '0123456789');
  assert.equal(toLatinDigits('۱۲٬۵۰۰ تومان، ٣ عدد, 7'), '12٬500 تومان، 3 عدد, 7');
  assert.equal(toLatinDigits(null), '');
});
