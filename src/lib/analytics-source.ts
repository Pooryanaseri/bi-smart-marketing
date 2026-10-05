/** Where analytics rows came from (Data Freshness, CLAUDE.md §10). */
export type AnalyticsSource =
  | { kind: 'snapshot'; asOf: string; computedAt: string }
  | { kind: 'live' };

// as_of is selected as text (as_of_text): node-pg turns SQL dates into local
// midnight, which would shift the day in timezones ahead of UTC.
export function sourceFrom(rows: { as_of_text?: unknown; computed_at?: unknown }[]): AnalyticsSource {
  const r = rows[0];
  if (!r || typeof r.as_of_text !== 'string') return { kind: 'live' };
  return { kind: 'snapshot', asOf: r.as_of_text, computedAt: new Date(String(r.computed_at)).toISOString() };
}
