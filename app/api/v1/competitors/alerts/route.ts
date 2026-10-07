import { api, asOfParam } from '@/lib/api';
import { getAlerts } from '@/modules/competitors';

/** GET /api/v1/competitors/alerts?as_of=&all= — competitor alerts with a margin-aware recommendation; never an automatic price change (PDF §17). */
export const GET = api(async ({ req, db }) => {
  const asOf = asOfParam(req);
  const rows = await getAlerts(db, asOf);
  return { as_of: asOf, alerts: req.nextUrl.searchParams.get('all') === 'true' ? rows : rows.filter((a) => a.alert !== 'none') };
});
