import { api, uuidParam } from '@/lib/api';
import { getLoyaltyAccount } from '@/modules/loyalty';

/** GET /api/v1/loyalty/account?customer_id= — points, tier, its expiry and the next tier (null before the first accrual). */
export const GET = api(async ({ req, db }) => {
  const customerId = uuidParam(req, 'customer_id')!;
  return { customer_id: customerId, account: await getLoyaltyAccount(db, customerId) };
});
