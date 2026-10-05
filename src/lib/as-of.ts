/** Analysis date (YYYY-MM-DD). ANALYTICS_AS_OF pins it (demo data is anchored to 2026-10-01). */
export function analyticsAsOf(): string {
  const pinned = process.env.ANALYTICS_AS_OF?.trim();
  if (pinned && /^\d{4}-\d{2}-\d{2}$/.test(pinned)) return pinned;
  return new Date().toISOString().slice(0, 10);
}
