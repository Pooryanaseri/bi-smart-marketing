import { isoToJalali, jalaliToIso } from './jalali.mjs';

const months = 'فروردین اردیبهشت خرداد تیر مرداد شهریور مهر آبان آذر دی بهمن اسفند'.split(' ');
const shift = (day, n) => new Date(Date.parse(day + 'T12:00:00Z') + n * 86400000).toISOString().slice(0, 10);
export function salesPeriod(text, today, rollingDays, rollingEnd) {
  const { jy, jm } = isoToJalali(today);
  const tomorrow = shift(today, 1);
  const saturday = shift(today, -((new Date(today + 'T12:00:00Z').getUTCDay() + 1) % 7));
  let end = rollingEnd, start = shift(end, -rollingDays);
  if (/ماه (قبل|پیش)|ماه گذشته/.test(text) && !/[۰-۹0-9٠-٩]\s*ماه/.test(text)) {
    end = jalaliToIso(jy, jm, 1);
    start = jalaliToIso(jm === 1 ? jy - 1 : jy, jm === 1 ? 12 : jm - 1, 1);
  } else if (/این ماه|ماه جاری|از اول ماه/.test(text)) {
    start = jalaliToIso(jy, jm, 1); end = tomorrow;
  } else if (/هفته (قبل|پیش|گذشته)/.test(text) && !/[۰-۹0-9٠-٩]\s*هفته/.test(text)) {
    start = shift(saturday, -7); end = saturday;
  } else if (/این هفته|هفته جاری|از شنبه/.test(text)) {
    start = saturday; end = tomorrow;
  } else {
    const month = months.findIndex(m => text.includes('از اول ' + m));
    if (month >= 0) { start = jalaliToIso(month + 1 > jm ? jy - 1 : jy, month + 1, 1); end = tomorrow; }
  }
  const fmt = new Intl.DateTimeFormat('fa-IR', { dateStyle: 'medium', timeZone: 'UTC' });
  const label = [start, shift(end, -1)].map(d => fmt.format(new Date(d + 'T12:00:00Z'))).join(' تا ');
  return { start, end, days: Math.round((Date.parse(end) - Date.parse(start)) / 86400000), label };
}
