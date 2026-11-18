import { api, asOfParam, page } from '@/lib/api';
import { getCustomerRfmPage } from '@/modules/customer-intelligence';

/** GET /api/v1/analytics/rfm?as_of=&segment=&limit=&offset= */
export const GET = api(async ({ req, db }) => {
  const asOf = asOfParam(req);
  const { limit, offset } = page(req);
  const segment = req.nextUrl.searchParams.get('segment');
  const customers = await getCustomerRfmPage(db, asOf, segment, limit, offset);
  return { as_of: asOf, customers, limit, offset };
});
