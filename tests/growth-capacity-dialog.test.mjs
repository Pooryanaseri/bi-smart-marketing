import test from 'node:test';
import assert from 'node:assert/strict';
import { parseLimits, scenario, preview, describe, draftLink } from '../src/lib/growth-dialog.ts';
import { growthIntent } from '../src/lib/growth-guidance.ts';
import { resources } from '../src/lib/growth-target.ts';
import { plusDays } from '../src/lib/coaching.mjs';
import { capacityReport, markWeek, strategy } from '../src/lib/growth-strategy.ts';

const today = '2026-12-22',
  now = new Date('2026-12-22T10:30:00Z');
test('first turn routing respects denials, time, SMS and ambiguity without swallowing requests for analytics', () => {
  for (const [message, expected] of [
    ['امروز ۲۰ دقیقه وقت دارم ولی نمی‌خوام به مشتری زنگ بزنم', { minutes: 20, contacts: true }],
    ['امروز تماس نگیر فقط پیامک بفرست', { smsOnly: true, contacts: true }],
    ['امروز تماس تلفنی نمیخوام فقط پیامک', { smsOnly: true, contacts: true }],
    ['امروز ۲۰ دقیقه وقت دارم ولی از تماس با مشتری معذورم', { minutes: 20, contacts: true }],
    ['امروز به هیچ مشتری زنگ نزن', { contacts: true }],
    ['امروز تماس تلفنی نمی‌تونم بگیرم', { contacts: true }],
    ['امروز ۱۵ دقیقه وقت دارم اما فقط پیامک بفرست', { minutes: 15, smsOnly: true }],
    ['امروز ده دقیقه بیشتر وقت ندارم', { minutes: 10 }],
    ['امروز بیست دقیقه وقت دارم', { minutes: 20 }],
    ['امروز فقط سه ربع وقت دارم', { minutes: 45 }],
    ['امروز یک ساعت و ربع وقت دارم', { minutes: 75 }],
    ['امروز یک ساعت و نیم وقت دارم', { minutes: 90 }],
    ['امروز ۲۰ دقیقه وقت دارم ولی پیامک نفرست', { minutes: 20, noSms: true }],
  ]) {
    assert.equal(growthIntent(message, []), true, message);
    assert.deepEqual(parseLimits(message, now).value, expected, message);
    assert.deepEqual(parseLimits(describe(expected), now).value, expected, message);
  }
  for (const message of [
    'پیامک فقط برای خریداران قبلی',
    'تا ساعت ۳ وقت دارم',
    '۳۰ دقیقه وقت داشتم ولی الان اصلاً وقت ندارم',
    'تماس فقط با مشتری‌های قبلی مجازه',
    'فقط پیامک ولی پیامک نفرست',
  ]) {
    assert.ok(growthIntent(message, []), message);
    assert.ok(parseLimits(message, now).question, message);
    assert.deepEqual(parseLimits(message, now).value, {});
  }
  assert.equal(growthIntent('فروش ۷ روز اخیر چقدر بود؟', []), false);
});
test('Tehran deadlines are time-zone stable and follow-up keeps previous restrictions', () => {
  for (const [m, n] of [
    ['تا ساعت ۱۵:۳۰ وقت دارم', 90],
    ['تا ساعت ۳ عصر وقت دارم', 60],
    ['تا ساعت ۱۴:۰۰ وقت دارم', 0],
  ])
    assert.equal(parseLimits(m, now).value.minutes, n, m);
  for (const m of ['تا ساعت ۱۳:۳۰ وقت دارم', 'تا ساعت ۲۵:۷۰', 'تا ساعت ۳ یا ۴', 'تا ساعت ۱۵:۲۰ و ۱۰ دقیقه'])
    assert.ok(parseLimits(m, now).question, m);
  const m = 'تا ساعت ۳ وقت دارم و زنگ نزن';
  const history = [
    { role: 'user', text: m },
    { role: 'assistant', text: 'مربی رشد · ' + parseLimits(m, now).question },
  ];
  assert.equal(growthIntent('۱۵:۳۰', history), true);
  assert.deepEqual(scenario('۱۵:۳۰', history, today, now).value, { minutes: 90, contacts: true });
});
test('SMS-only is retained in form and keeps both ordinary channels out', () => {
  const v = parseLimits('امروز ۱۵ دقیقه وقت دارم اما فقط پیامک بفرست').value;
  assert.match(draftLink(v, today, 2), /smsOnly=true/);
  const limits = resources({ minutes: 60 }, v);
  assert.deepEqual(limits.unavailable, ['contacts', 'addons']);
  assert.match(
    preview('فقط پیامک', {}, { day: { limits, pace: { date: today } } }, today, []),
    /پیامی ارسال نشده/,
  );
});
const make = (zeros) =>
  Array.from({ length: 91 }, (_, i) => {
    const active = !zeros.includes(Math.floor(i / 7));
    return {
      date: plusDays(today, -1 - i),
      valid: true,
      orders: +active,
      sales: active ? 100 : 0,
      profit: active ? 20 : 0,
      holiday: false,
    };
  });
test('five non-selling weeks count as zero in 13, rather than eight wins out of eight', () => {
  const data = make([5, 7, 9, 11, 12]);
  const report = capacityReport(data, today, true);
  const s = strategy(
    { days: 14, date: today, sales: { remaining: 1200 }, forecast: { capacity: report.weeks } },
    today,
    '',
  );
  assert.equal(s.n, 13);
  assert.equal(s.joint, 8);
  assert.equal(report.coverage.zero.length, 5);
  assert.ok(report.coverage.zero.every((x) => x.reason === 'unknown'));
  assert.equal(capacityReport(data, today, true, { first: plusDays(today, -51) }).weeks, null);
});
test('distinguish closures, open without orders, bad data and halted trading without overwriting invoices', () => {
  const data = make([0, 2]);
  data.slice(14, 21).forEach((d) => (d.holiday = true));
  const start = plusDays(today, -7);
  const report = (reason) => capacityReport(data, today, true, { notes: markWeek({}, today, start, reason) });
  assert.deepEqual(
    report('open').coverage.zero.map((z) => z.reason),
    ['open', 'holiday'],
  );
  assert.equal(report('open').weeks.length, 13);
  assert.equal(report('stopped').weeks, null);
  assert.equal(report('missing').weeks, null);
  assert.equal(report('clear').weeks.length, 13);
  assert.throws(() => markWeek({}, today, today, 'open'));
  assert.throws(() => markWeek({}, today, start, 'unrecognized'));
  assert.equal(capacityReport(data, today, true, { silent: [start] }).weeks, null);
  assert.equal(capacityReport(data, today, true, { cashConflict: true }).weeks, null);
  assert.equal(capacityReport(data, today, false).weeks, null);
  data[0] = { ...data[0], orders: 1, sales: 400, profit: 60 };
  assert.equal(report('stopped').weeks[0].sales, 400);
  assert.equal(capacityReport([...data, data[0]], today, true).weeks, null);
});
