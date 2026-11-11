// «تصمیم در بله»: the owner lists what waits for approval and decides it from the chat, by the item's own code (a piece
// of its id, so a changed list never decides another item). Pure parts; the webhook path was run by hand (README).
import { test } from 'node:test';
import assert from 'node:assert/strict';
import { codeOf, decidedText, decisionIntent, decisionsKeyboard, decisionsText } from '../src/lib/bale-decisions.mjs';
import { digestText } from '../scripts/jobs/notify-owner.mjs';

const ITEMS = [
  { id: '15243497-673e-5643-827b-98c5582c17c7', kind: 'campaign', title: 'کمپین «حراج پاییزه» منتظر تأیید است', summary: 'به ۱۲ مشتری پیام می‌رود', expectedProfit: 850000 },
  { id: 'abcdef12-0000-4000-8000-000000000001', kind: 'bundle', title: 'بسته «شال + کیف» با ۵٪ تخفیف', expectedProfit: null },
];

test('intent: the list, approve or reject by code (Persian or Latin digits); anything else is not a decision', () => {
  assert.deepEqual(decisionIntent('تصمیم‌ها'), { kind: 'list' });
  assert.deepEqual(decisionIntent(' تصمیم ها '), { kind: 'list' });
  assert.deepEqual(decisionIntent('تأیید 152434'), { kind: 'decide', approve: true, code: '152434' });
  assert.deepEqual(decisionIntent('تایید ۱۵۲۴۳۴'), { kind: 'decide', approve: true, code: '152434' });
  assert.deepEqual(decisionIntent('رد ABCDEF'), { kind: 'decide', approve: false, code: 'abcdef' });
  for (const t of ['تأیید', 'تأیید 12', '۲ شال نخی', 'رد کن همه رو', 'تأیید 1524345']) assert.equal(decisionIntent(t), null, t);
});

test('code, list, buttons and answers', () => {
  assert.equal(codeOf(ITEMS[0].id), '152434');
  const text = decisionsText(ITEMS, 'پوشاک نگارین');
  assert.match(text, /سود اضافه مورد انتظار: ۸۵۰٬۰۰۰ تومان/);
  assert.match(text, /کد: 152434/);
  assert.match(text, /کد: abcdef/);
  assert.match(decisionsText([], 'پوشاک نگارین'), /چیزی منتظر تأیید شما نیست/);
  const kb = decisionsKeyboard(ITEMS);
  assert.deepEqual(kb.keyboard.map((r) => r.map((b) => b.text)), [['تأیید 152434', 'رد 152434'], ['تأیید abcdef', 'رد abcdef'], ['تصمیم‌ها']]);
  assert.ok(kb.keyboard.flat().every((b) => decisionIntent(b.text)), 'every button is understood');
  assert.match(decidedText(ITEMS[0], false), /رد از بله/);
});

test('the morning digest in Bale says decisions can be made there; the SMS does not', () => {
  const s = { campaigns: 2, suggestions: 0, bundles: 1 };
  assert.match(digestText(s, 'https://shop.example.ir', null, true), /«تصمیم‌ها» را بفرستید/);
  assert.doesNotMatch(digestText(s, 'https://shop.example.ir'), /تصمیم‌ها/);
  assert.doesNotMatch(digestText({ suggestions: 3 }, 'https://shop.example.ir', null, true), /«تصمیم‌ها»/, 'only campaigns and bundles are decided there');
});
