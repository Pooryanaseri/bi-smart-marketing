// Jalali conversion and the occasions list (item 15). Pure.
import { test } from 'node:test';
import assert from 'node:assert/strict';
import { isoToJalali, jalaliToIso, occasionsForYear } from '../src/lib/jalali.mjs';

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
