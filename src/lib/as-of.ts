/** Today's date on the business calendar (Asia/Tehran), as YYYY-MM-DD. */
export function businessToday(now: Date = new Date()): string {
  return new Intl.DateTimeFormat('en-CA', { timeZone: 'Asia/Tehran' }).format(now);
}

/** Analysis date (YYYY-MM-DD): today in Tehran. ANALYTICS_AS_OF pins it (tests and local sample data at 2026-10-01). */
export function analyticsAsOf(): string {
  const pinned = process.env.ANALYTICS_AS_OF?.trim();
  if (pinned && /^\d{4}-\d{2}-\d{2}$/.test(pinned)) return pinned;
  return businessToday();
}

/**
 * node-pg turns a SQL `date` into a JS Date at LOCAL midnight; reading it back
 * with toISOString() shifts the day in timezones ahead of UTC. Use the local
 * calendar fields instead.
 */
export function pgDateToIso(v: unknown): string | null {
  if (v === null || v === undefined) return null;
  if (typeof v === 'string') return v.slice(0, 10);
  if (v instanceof Date) {
    const p = (n: number) => String(n).padStart(2, '0');
    return `${v.getFullYear()}-${p(v.getMonth() + 1)}-${p(v.getDate())}`;
  }
  return null;
}
