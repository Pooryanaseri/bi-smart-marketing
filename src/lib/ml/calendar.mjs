// Calendar flags for weekly forecasts (Jalali): Nowruz, the southern tourist season, paydays and subsidy days.
// Pure (tested in tests/forecast-calendar.test.mjs). A flag is the share of a week's 7 days inside the event;
// its effect on sales is never assumed here: the forecast estimates it from the store's own history.
import { isoToJalali } from '../jalali.mjs';

export const FLAG_KEYS = ['nowruz', 'tourist_peak', 'payday', 'subsidy'];
export const FLAG_FA = { nowruz: 'نوروز و خرید شب عید', tourist_peak: 'فصل گردشگری', payday: 'روزهای حقوق', subsidy: 'روز واریز یارانه' };

/**
 * cfg: { touristMonths: Jalali months of the tourist season (default Dey and Bahman, the southern coast's winter),
 *        paydayFromDay: day of the Jalali month from which salaries are in hand (default 25),
 *        subsidyDay: day of the month the cash subsidy usually lands (none by default: the owner sets it) }.
 * Nowruz: 20 Esfand to 13 Farvardin (the shopping before it and the holidays); the Nowruz holidays also count as
 * tourist season.
 */
export const DEFAULT_CALENDAR = { touristMonths: [10, 11], paydayFromDay: 25, subsidyDay: null };

const addDays = (d, n) => new Date(Date.parse(`${d}T00:00:00Z`) + n * 86_400_000).toISOString().slice(0, 10);

/** { nowruz, tourist_peak, payday, subsidy } as shares (0..1) of the 7 days from weekStart. */
export function weekFlags(weekStart, cfg = DEFAULT_CALENDAR) {
  const c = { ...DEFAULT_CALENDAR, ...cfg };
  const out = Object.fromEntries(FLAG_KEYS.map((k) => [k, 0]));
  for (let i = 0; i < 7; i++) {
    const { jm, jd } = isoToJalali(addDays(weekStart, i));
    const nowruz = (jm === 12 && jd >= 20) || (jm === 1 && jd <= 13);
    if (nowruz) out.nowruz++;
    if ((c.touristMonths ?? []).includes(jm) || (jm === 1 && jd <= 13)) out.tourist_peak++;
    if (c.paydayFromDay && jd >= c.paydayFromDay) out.payday++;
    if (c.subsidyDay && jd >= c.subsidyDay && jd <= c.subsidyDay + 2) out.subsidy++;
  }
  for (const k of FLAG_KEYS) out[k] = Math.round((out[k] / 7) * 1000) / 1000;
  return out;
}
