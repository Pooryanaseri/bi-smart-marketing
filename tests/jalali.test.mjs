// Jalali conversion and the occasions list (item 15). Pure.
import { test } from 'node:test';
import assert from 'node:assert/strict';
import { allOccasionsForYear, hijriOf, isoToJalali, jalaliToIso, lunarOccasionsForYear, occasionsForYear } from '../src/lib/jalali.mjs';

test('known dates convert both ways (leap years included)', () => {
  assert.equal(jalaliToIso(1405, 1, 1), '2026-03-21');
  assert.equal(jalaliToIso(1403, 1, 1), '2024-03-20');
  assert.equal(jalaliToIso(1403, 12, 30), '2025-03-20', '1403 is a leap year');
  assert.equal(jalaliToIso(1405, 7, 9), '2026-10-01');
  assert.deepEqual(isoToJalali('2026-12-21'), { jy: 1405, jm: 9, jd: 30 });
  // the formatter used across the app agrees
  for (const d of ['2025-01-01', '2026-06-15', '2027-03-20', '2027-03-21']) {
    const { jy, jm, jd } = isoToJalali(d);
    const fa = new Intl.DateTimeFormat('en-u-ca-persian', { year: 'numeric', month: 'numeric', day: 'numeric', timeZone: 'UTC' }).format(new Date(`${d}T00:00:00Z`));
    assert.equal(fa.replace(/ AP$/, ''), `${jm}/${jd}/${jy}`, d);
    assert.equal(jalaliToIso(jy, jm, jd), d);
  }
});

test('occasions of 1405: fixed solar dates, Chaharshanbe Suri on the last Tuesday, Black Friday on the last Friday of November', () => {
  const o = Object.fromEntries(occasionsForYear(1405).map((x) => [x.key, x]));
  assert.equal(o.nowruz.event_date, '2026-03-21');
  assert.equal(o.nowruz.end_date, '2026-04-02');
  assert.equal(o.yalda.event_date, '2026-12-21');
  assert.equal(new Date(`${o.chaharshanbe_suri.event_date}T00:00:00Z`).getUTCDay(), 2);
  assert.ok(o.chaharshanbe_suri.event_date < o.nowruz.event_date);
  assert.equal(o.black_friday.event_date, '2026-11-27');
  assert.equal(o.school_reopening.event_date, '2026-09-23');
});

test('lunar occasions: on their Hijri (Umm al-Qura) date, marked approximate, moving ~11 days a year', () => {
  const y = lunarOccasionsForYear(1403);
  const by = (k) => y.filter((o) => o.key === k);
  // official Iranian dates of 1403: Tasua 25 Tir, Eid al-Fitr 21-22 Farvardin, Mother's Day 2 Dey (computed may be a day early)
  assert.equal(by('tasua_ashura')[0].event_date, jalaliToIso(1403, 4, 25));
  const near = (iso, jm, jd) => Math.abs(Date.parse(iso) - Date.parse(jalaliToIso(1403, jm, jd))) <= 86400000;
  assert.ok(near(by('eid_fitr')[0].event_date, 1, 21));
  assert.ok(near(by('mother_day')[0].event_date, 10, 2));
  for (const o of y) {
    assert.equal(o.approximate, true);
    assert.ok(o.event_date >= jalaliToIso(1403, 1, 1) && o.event_date < jalaliToIso(1404, 1, 1));
  }
  const months = { eid_fitr: [10, 1], eid_adha: [12, 10], mother_day: [6, 20], father_day: [7, 13], ramadan: [9, 1] };
  for (const [k, [hm, hd]] of Object.entries(months)) for (const o of by(k)) assert.deepEqual(hijriOf(o.event_date), { hm, hd }, k);
  // Ramadan ends the day before Eid al-Fitr or on it (29 or 30 days)
  const ram = lunarOccasionsForYear(1404).find((o) => o.key === 'ramadan');
  const fitr = lunarOccasionsForYear(1404).filter((o) => o.key === 'eid_fitr').map((o) => o.event_date);
  assert.equal(fitr.length, 2, 'a lunar year is ~354 days: Eid al-Fitr falls twice in 1404');
  assert.ok(ram.end_date <= fitr[1] && Date.parse(fitr[1]) - Date.parse(ram.end_date) <= 2 * 86400000);
  const a = by('eid_adha')[0].event_date, b = lunarOccasionsForYear(1404).find((o) => o.key === 'eid_adha').event_date;
  const shift = (Date.parse(a) + 365 * 86400000 - Date.parse(b)) / 86400000;
  assert.ok(shift >= 10 && shift <= 12, `moves ${shift} days`);
  // the combined list is sorted and contains both kinds
  const all = allOccasionsForYear(1405).map((o) => o.event_date);
  assert.deepEqual(all, [...all].sort());
  assert.ok(allOccasionsForYear(1405).some((o) => o.key === 'nowruz') && allOccasionsForYear(1405).some((o) => o.key === 'father_day'));
});
