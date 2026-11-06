// The app speaks the seller's language (src/lib/plain-words.mjs): no technical word in the Persian text of a page or a
// message the app writes. Comments and the counter assistant's keyword patterns (what a seller may type) are exempt.
import { test } from 'node:test';
import assert from 'node:assert/strict';
import { readdirSync, readFileSync, statSync } from 'node:fs';
import path from 'node:path';
import { JARGON } from '../src/lib/plain-words.mjs';

const ROOT = path.resolve(import.meta.dirname, '..');
const walk = (d) => readdirSync(d).flatMap((f) => {
  const p = path.join(d, f);
  return statSync(p).isDirectory() ? walk(p) : /\.(tsx|ts|mjs)$/.test(f) && !/\.d\.mts$/.test(f) ? [p] : [];
});
const files = [...walk(path.join(ROOT, 'app')), ...walk(path.join(ROOT, 'src'))].filter((f) => !f.endsWith('plain-words.mjs'));

test('no technical word reaches a page: each has its plain words', () => {
  const hits = [];
  for (const f of files) {
    readFileSync(f, 'utf8').split('\n').forEach((line, i) => {
      const t = line.trim();
      if (t.startsWith('//') || t.startsWith('*') || t.startsWith('/*') || /\bre: \//.test(t)) return;
      if (!/[؀-ۿ]/.test(t)) return;                     // only lines with Persian text: what a person reads
      for (const [word, plain] of JARGON) {
        const re = /^[A-Z]+$/.test(word) ? new RegExp(`\\b${word}\\b`) : new RegExp(word);
        if (re.test(t)) hits.push(`${path.relative(ROOT, f)}:${i + 1}: «${word}» → «${plain}»`);
      }
    });
  }
  assert.deepEqual(hits, []);
});

test('a text the database wrote is said in plain words when shown; a product name is never touched', async () => {
  const { plain } = await import('../src/lib/plain-words.mjs');
  assert.equal(plain('این تخفیف سود خالص افزایشی ندارد.'), 'این تخفیف سود اضافه ندارد.');
  assert.equal(plain('۵ مشتری در معرض ریزش؛ احتمال ریزش ۴۰٪'), '۵ مشتری در حال رفتن؛ احتمال رفتن ۴۰٪');
  assert.equal(plain('پیشنهاد باندل شامپو ضد ریزش مو'), 'پیشنهاد بسته شامپو ضد ریزش مو', 'a bare word inside a product name stays');
  assert.equal(plain(12), 12);
});

test('today\'s path: the same steps in order, each done from the data, the first undone is next', async () => {
  const { todayPath } = await import('../src/lib/today-path.mjs');
  const fresh = todayPath({ owner: true, todayRevenue: 0, planItems: 3, planApproved: false, calls: 2, waiting: 1 });
  assert.deepEqual(fresh.steps.map((s) => [s.key, s.done]), [['sell', false], ['plan', false], ['calls', false], ['decide', false]]);
  assert.equal(fresh.next, 'فروش‌های امروز را ثبت کنید');
  const later = todayPath({ owner: true, todayRevenue: 500000, planItems: 3, planApproved: true, calls: 0, waiting: 1 });
  assert.equal(later.next, 'به پیشنهادهای منتظر جواب بدهید');
  assert.equal(todayPath({ owner: true, todayRevenue: 1, planItems: 0, planApproved: false, calls: 0, waiting: 0 }).next, null);
  const staff = todayPath({ owner: false, todayRevenue: 0, planItems: 3, planApproved: false, calls: 1, waiting: 4 });
  assert.deepEqual(staff.steps.map((s) => s.key), ['sell', 'calls'], 'staff: only what is theirs');
});
