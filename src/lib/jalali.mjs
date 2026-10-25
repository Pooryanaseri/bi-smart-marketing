// Jalali (Solar Hijri) <-> Gregorian, the standard arithmetic algorithm (jalaali-js, Borkowski), valid for
// years 1 to 3177 Jalali. Used to place Iranian occasions on the calendar.
const div = (a, b) => Math.trunc(a / b);
const BREAKS = [-61, 9, 38, 199, 426, 686, 756, 818, 1111, 1181, 1210, 1635, 2060, 2097, 2192, 2262, 2324, 2394, 2456, 3178];

function jalCal(jy) {
  const gy = jy + 621;
  let leapJ = -14, jp = BREAKS[0], jump = 0;
  for (let i = 1; i < BREAKS.length; i++) {
    const jm = BREAKS[i];
    jump = jm - jp;
    if (jy < jm) break;
    leapJ += div(jump, 33) * 8 + div(jump % 33, 4);
    jp = jm;
  }
  let n = jy - jp;
  leapJ += div(n, 33) * 8 + div((n % 33) + 3, 4);
  if (jump % 33 === 4 && jump - n === 4) leapJ += 1;
  const leapG = div(gy, 4) - div((div(gy, 100) + 1) * 3, 4) - 150;
  const march = 20 + leapJ - leapG;
  if (jump - n < 6) n = n - jump + div(jump + 4, 33) * 33;
  let leap = (((n + 1) % 33) - 1) % 4;
  if (leap === -1) leap = 4;
  return { leap, gy, march };
}
function g2d(gy, gm, gd) {
  const d = div((gy + div(gm - 8, 6) + 100100) * 1461, 4) + div(153 * ((gm + 9) % 12) + 2, 5) + gd - 34840408;
  return d - div(div(gy + 100100 + div(gm - 8, 6), 100) * 3, 4) + 752;
}
function d2g(jdn) {
  let j = 4 * jdn + 139361631;
  j = j + div(div(4 * jdn + 183187720, 146097) * 3, 4) * 4 - 3908;
  const i = div(j % 1461, 4) * 5 + 308;
  const gd = div(i % 153, 5) + 1, gm = (div(i, 153) % 12) + 1, gy = div(j, 1461) - 100100 + div(8 - gm, 6);
  return { gy, gm, gd };
}
function j2d(jy, jm, jd) {
  const r = jalCal(jy);
  return g2d(r.gy, 3, r.march) + (jm - 1) * 31 - div(jm, 7) * (jm - 7) + jd - 1;
}
function d2j(jdn) {
  const { gy } = d2g(jdn);
  let jy = gy - 621;
  const r = jalCal(jy);
  let k = jdn - g2d(gy, 3, r.march);
  if (k >= 0) {
    if (k <= 185) return { jy, jm: 1 + div(k, 31), jd: (k % 31) + 1 };
    k -= 186;
  } else {
    jy -= 1; k += 179;
    if (r.leap === 1) k += 1;
  }
  return { jy, jm: 7 + div(k, 30), jd: (k % 30) + 1 };
}

const iso = ({ gy, gm, gd }) => `${gy}-${String(gm).padStart(2, '0')}-${String(gd).padStart(2, '0')}`;
/** 'YYYY-MM-DD' Gregorian of a Jalali date. */
export const jalaliToIso = (jy, jm, jd) => iso(d2g(j2d(jy, jm, jd)));
/** Jalali {jy, jm, jd} of a 'YYYY-MM-DD' Gregorian date. */
export function isoToJalali(s) {
  const [gy, gm, gd] = s.split('-').map(Number);
  return d2j(g2d(gy, gm, gd));
}
const addDays = (s, n) => new Date(Date.parse(`${s}T00:00:00Z`) + n * 86400000).toISOString().slice(0, 10);

/**
 * Iranian occasions with a fixed solar date (lunar ones move every year and are not listed), plus Black Friday.
 * Returns [{key, title, type, event_date, end_date}] for Jalali year jy.
 */
export function occasionsForYear(jy) {
  const nowruz = jalaliToIso(jy, 1, 1);
  // Chaharshanbe Suri: the evening of the last Tuesday before Nowruz
  let suri = addDays(nowruz, -1);
  while (new Date(`${suri}T00:00:00Z`).getUTCDay() !== 2) suri = addDays(suri, -1);
  // Black Friday: the last Friday of November of the Gregorian year in which this Jalali year's autumn falls
  const gy = Number(jalaliToIso(jy, 9, 1).slice(0, 4));
  let bf = `${gy}-11-30`;
  while (new Date(`${bf}T00:00:00Z`).getUTCDay() !== 5) bf = addDays(bf, -1);
  return [
    { key: 'nowruz', title: 'نوروز', type: 'holiday', event_date: nowruz, end_date: jalaliToIso(jy, 1, 13) },
    { key: 'chaharshanbe_suri', title: 'چهارشنبه‌سوری', type: 'holiday', event_date: suri, end_date: null },
    { key: 'teacher_day', title: 'روز معلم', type: 'holiday', event_date: jalaliToIso(jy, 2, 12), end_date: null },
    { key: 'school_reopening', title: 'بازگشایی مدارس', type: 'seasonal', event_date: jalaliToIso(jy, 7, 1), end_date: null },
    { key: 'black_friday', title: 'بلک فرایدی', type: 'promotion', event_date: bf, end_date: null },
    { key: 'yalda', title: 'شب یلدا', type: 'holiday', event_date: jalaliToIso(jy, 9, 30), end_date: null },
    { key: 'sepandarmazgan', title: 'سپندارمذگان', type: 'holiday', event_date: jalaliToIso(jy, 11, 29), end_date: null },
  ].sort((a, b) => (a.event_date < b.event_date ? -1 : 1));
}

// Lunar (Hijri) occasions. Their Gregorian date moves ~11 days a year; it is computed with the Umm al-Qura
// calendar of Intl. Iran's official date (moon sighting) can differ by a day, so these are marked approximate:
// the owner checks them against the official calendar and can edit the date.
const HIJRI = [
  // month, day, key, title, type, extra days
  [6, 20, 'mother_day', 'روز مادر (ولادت حضرت فاطمه)', 'holiday', 0],
  [7, 13, 'father_day', 'روز پدر (ولادت امام علی)', 'holiday', 0],
  [7, 27, 'mabath', 'عید مبعث', 'holiday', 0],
  [8, 15, 'nime_shaban', 'نیمه شعبان', 'holiday', 0],
  [9, 1, 'ramadan', 'ماه رمضان', 'seasonal', 28],
  [10, 1, 'eid_fitr', 'عید فطر', 'holiday', 1],
  [12, 10, 'eid_adha', 'عید قربان', 'holiday', 0],
  [12, 18, 'eid_ghadir', 'عید غدیر', 'holiday', 0],
  // mourning: on the calendar so promotions are not planned on it
  [1, 9, 'tasua_ashura', 'تاسوعا و عاشورا (عزاداری؛ مناسب پیام تبلیغاتی نیست)', 'other', 1],
];
let hijriFmt;
/** Umm al-Qura Hijri month and day of an ISO date. */
export function hijriOf(iso) {
  hijriFmt ??= new Intl.DateTimeFormat('en-u-ca-islamic-umalqura-nu-latn', { timeZone: 'UTC', month: 'numeric', day: 'numeric' });
  const parts = hijriFmt.formatToParts(new Date(`${iso}T00:00:00Z`));
  return { hm: Number(parts.find((p) => p.type === 'month').value), hd: Number(parts.find((p) => p.type === 'day').value) };
}

/** Lunar occasions starting within Jalali year jy (a Hijri date can fall twice in one Jalali year). */
export function lunarOccasionsForYear(jy) {
  const first = jalaliToIso(jy, 1, 1);
  const next = jalaliToIso(jy + 1, 1, 1);
  const out = [];
  for (let d = first; d < next; d = addDays(d, 1)) {
    const { hm, hd } = hijriOf(d);
    for (const [m, day, key, title, type, extra] of HIJRI) {
      if (hm === m && hd === day) out.push({ key, title, type, event_date: d, end_date: extra ? addDays(d, extra) : null, approximate: true });
    }
  }
  return out;
}

/** Fixed solar occasions and the approximate lunar ones of Jalali year jy, by date. */
export function allOccasionsForYear(jy) {
  return [...occasionsForYear(jy), ...lunarOccasionsForYear(jy)].sort((a, b) => (a.event_date < b.event_date ? -1 : a.event_date > b.event_date ? 1 : 0));
}

/** A Jalali month as ISO dates { y, m, from, to }; without a valid y/m, the current month in Tehran (pure but for "now"). */
export function jalaliMonthRange(y, m, now = new Date()) {
  const cur = isoToJalali(new Intl.DateTimeFormat('en-CA', { timeZone: 'Asia/Tehran' }).format(now));
  const jy = y >= 1390 && y <= 1499 ? y : cur.jy;
  const jm = m >= 1 && m <= 12 ? m : cur.jm;
  const next = jm === 12 ? jalaliToIso(jy + 1, 1, 1) : jalaliToIso(jy, jm + 1, 1);
  return { y: jy, m: jm, from: jalaliToIso(jy, jm, 1), to: new Date(Date.parse(`${next}T00:00:00Z`) - 86_400_000).toISOString().slice(0, 10) };
}
