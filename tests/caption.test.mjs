// «کپشن کالا»: real facts only, three tones, no fake scarcity (src/lib/caption.mjs).
import { test } from 'node:test';
import assert from 'node:assert/strict';
import { buildCaption } from '../src/lib/caption.mjs';

const p = { name: 'شال نخی طرح‌دار', price: 450000, category: 'شال و روسری', buyers30: 12, onHand: 2 };

test('the facts it states are the real ones; each tone ends with how to order', () => {
  for (const tone of ['friendly', 'simple', 'formal']) {
    const c = buildCaption(p, { store: 'پوشاک نگارین', tone, slot: { day: 3, hour: 19 } });
    assert.match(c.caption, /۴۵۰ هزار تومان/);
    assert.match(c.caption, /۱۲/);
    assert.match(c.caption, /۲ عدد/);
    assert.match(c.caption, /نگارین/);
    assert.ok(!/فقط امروز|عجله|تمام می‌شود|آخرین فرصت/.test(c.caption), 'no invented urgency');
  }
  const c = buildCaption(p, { store: 'پوشاک نگارین', tone: 'friendly', slot: { day: 3, hour: 19 } });
  assert.deepEqual(c.hashtags, ['#پوشاک_نگارین', '#شال_و_روسری', '#شال']);
  assert.equal(c.when.text, 'سه‌شنبه حدود ساعت ۱۸');
});

test('few sales are not boasted; plenty of stock is not mentioned; none in stock, no post', () => {
  const c = buildCaption({ ...p, buyers30: 1, onHand: 40 }, { store: 'x', tone: 'simple' });
  assert.ok(!/خرید در/.test(c.caption) && !/موجودی/.test(c.caption));
  assert.equal(c.when, null);
  assert.equal(buildCaption({ ...p, onHand: 0 }, { store: 'x', tone: 'simple' }).caption, null);
});
