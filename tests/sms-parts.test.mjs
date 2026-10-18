// SMS parts for the message preview (item 12). Pure functions.
import { test } from 'node:test';
import assert from 'node:assert/strict';
import { sentText, smsParts } from '../src/lib/sms.mjs';

test('Persian is UCS-2: 70 in one part, 67 per part beyond; GSM-7: 160 / 153; extended characters count twice', () => {
  assert.deepEqual(smsParts('س'.repeat(70)), { encoding: 'UCS-2', chars: 70, parts: 1, perPart: 70 });
  assert.equal(smsParts('س'.repeat(71)).parts, 2);
  assert.equal(smsParts('س'.repeat(134)).parts, 2);
  assert.equal(smsParts('س'.repeat(135)).parts, 3);
  assert.equal(smsParts('a'.repeat(160)).parts, 1);
  assert.equal(smsParts('a'.repeat(161)).parts, 2);
  assert.equal(smsParts('a'.repeat(159) + '€').chars, 161);
});

test('the opt-out link makes a short Persian message three parts', () => {
  const t = sentText('سلام، مجموعه جدید رسیده است؛ خوشحال می‌شویم سری بزنید.', 'https://shop.example.ir');
  assert.ok(t.includes('/u/'));
  assert.equal(smsParts(t).parts, 3);
});
