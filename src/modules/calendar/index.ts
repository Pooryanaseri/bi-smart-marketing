import type { PoolClient } from 'pg';
import { allOccasionsForYear, isoToJalali, lunarOccasionsForYear, type Occasion } from '@/lib/jalali.mjs';

/** Occasions calendar (item 15): upcoming events with a timing hint from last year's same occasion. */
export interface LeadEffect {
  last_occasion: string; baseline_daily_revenue: number | null; had_sales: boolean;
  windows: Record<'week_3' | 'week_2' | 'week_1' | 'event', { daily_revenue: number; change_pct: number | null; significant: boolean }> | null;
  suggested_start_days_before: 7 | 14 | 21 | null;
}
export interface UpcomingEvent { id: string; title: string; type: string; event_date: string; end_date: string | null; days_left: number; last: LeadEffect | null }

const addDays = (s: string, n: number) => new Date(Date.parse(`${s}T00:00:00Z`) + n * 86400000).toISOString().slice(0, 10);

const LUNAR_TITLES = new Set(lunarOccasionsForYear(1405).map((o) => o.title));
/** Lunar occasions are computed (Umm al-Qura) and may be a day off Iran's official date. */
export const isApproximate = (title: string) => LUNAR_TITLES.has(title);

/** The previous occurrence of the same Iranian occasion (solar: a Jalali year earlier; lunar: ~354 days earlier),
 *  else the same day a year earlier. */
export function lastYearDate(title: string, eventDate: string, endDate: string | null): { date: string; end: string | null } {
  const { jy } = isoToJalali(eventDate);
  const prev = [...allOccasionsForYear(jy - 1), ...allOccasionsForYear(jy)]
    .filter((o) => o.title === title && o.event_date <= addDays(eventDate, -300)).pop();
  if (prev) return { date: prev.event_date, end: prev.end_date };
  const shift = (d: string) => `${Number(d.slice(0, 4)) - 1}${d.slice(4) === '-02-29' ? '-02-28' : d.slice(4)}`;
  return { date: shift(eventDate), end: endDate ? shift(endDate) : null };
}

export async function getUpcoming(db: PoolClient, asOf: string): Promise<UpcomingEvent[]> {
  const rows = (await db.query(`SELECT id, title, type, event_date::text, end_date::text, (event_date - $1::date) AS days_left
    FROM public.events_calendar WHERE coalesce(end_date, event_date) >= $1::date AND event_date <= $1::date + 365 ORDER BY event_date`, [asOf])).rows;
  const out: UpcomingEvent[] = [];
  for (const r of rows) {
    const ly = lastYearDate(r.title, r.event_date, r.end_date);
    // only a past occasion can teach anything; one inside the data window
    const last = ly.date < asOf ? (await db.query('SELECT public.occasion_lead_effect($1::date, $2::date) AS e', [ly.date, ly.end])).rows[0].e : null;
    out.push({ ...r, days_left: Number(r.days_left), last });
  }
  return out;
}

/** Owner: add the Iranian occasions (solar and approximate lunar) of a Jalali year that are not on the calendar yet. */
export async function addOccasions(db: PoolClient, jy: number): Promise<number> {
  let added = 0;
  for (const o of allOccasionsForYear(jy) as Occasion[]) {
    const { rowCount } = await db.query(`INSERT INTO public.events_calendar (title, event_date, end_date, type)
      SELECT $1, $2::date, $3::date, $4 WHERE NOT EXISTS (SELECT 1 FROM public.events_calendar WHERE title = $1
        AND event_date BETWEEN $2::date - 3 AND $2::date + 3)`,   // a lunar date the owner moved by a day is the same occasion
      [o.title, o.event_date, o.end_date, o.type]);
    added += rowCount ?? 0;
  }
  return added;
}

/** Owner: move an event by whole days (to match the official date of a lunar occasion). RLS keeps it to the own seller. */
export async function shiftEvent(db: PoolClient, id: string, days: number) {
  const { rowCount } = await db.query(`UPDATE public.events_calendar SET event_date = event_date + $2::integer,
    end_date = end_date + $2::integer WHERE id = $1`, [id, days]);
  if (!rowCount) throw new Error('رویداد یافت نشد.');
}

export { addDays };
