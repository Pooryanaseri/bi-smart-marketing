import { api, found } from '@/lib/api';

/** GET /api/v1/customers/{id} — profile, consent per channel, wallet balance. */
export const GET = api(async ({ db, params }) => {
  const c = found((await db.query(
    `SELECT c.id, c.code, c.first_name, c.last_name, c.phone, c.email, c.birth_date, c.city, c.region,
            c.consent_sms, c.consent_email, c.archived_for_marketing, c.erased_at IS NOT NULL AS erased, c.created_at, c.updated_at,
            coalesce(w.balance, 0) AS wallet_balance
       FROM public.customers c LEFT JOIN public.wallet_accounts w ON w.seller_id = c.seller_id AND w.customer_id = c.id
      WHERE c.id = $1`, [params.id])).rows[0]);
  return { customer: c };
});
