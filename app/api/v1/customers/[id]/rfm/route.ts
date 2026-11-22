import { getCustomerRfmDetail } from '@/modules/customer-intelligence';
import { api, asOfParam, found } from '@/lib/api';

/** GET /api/v1/customers/{id}/rfm?as_of= — scores, segment and the evidence behind them (GR-09). */
export const GET = api(async ({ req, db, params }) => {
  const asOf = asOfParam(req);
  const r = found(await getCustomerRfmDetail(db, asOf, params.id),
    'مشتری یافت نشد یا خرید معتبری ندارد.');
  return { as_of: asOf, rfm: r };
});
