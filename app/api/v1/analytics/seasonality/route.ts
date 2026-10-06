import { api, asOfParam } from '@/lib/api';
import { getEventEffect, getSeasonalProfile } from '@/modules/forecast';

/** GET /api/v1/analytics/seasonality?as_of= — season index per category (with how often each season was observed) and calendar event effects. */
export const GET = api(async ({ req, db }) => {
  const asOf = asOfParam(req);
  return { as_of: asOf, seasons: await getSeasonalProfile(db, asOf), events: await getEventEffect(db, asOf) };
});
