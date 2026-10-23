import { api, page } from '@/lib/api';

/** GET /api/v1/customers?q=&limit=&offset= — the seller's customers (RLS-scoped). */
export const GET = api(async ({ req, db }) => {
  const { limit, offset } = page(req);
  // the text is matched literally: % and _ would otherwise be wildcards ("_" matched every customer)
  const q = req.nextUrl.searchParams.get('q')?.trim().replace(/[\\%_]/g, (c) => `\\${c}`) || null;
  const { rows } = await db.query(
    `SELECT id, code, first_name, last_name, phone, email, city, region, consent_sms, consent_email,
            archived_for_marketing, erased_at IS NOT NULL AS erased, created_at
       FROM public.customers
      WHERE $1::text IS NULL OR code ILIKE '%' || $1 || '%' OR concat_ws(' ', first_name, last_name) ILIKE '%' || $1 || '%'
      ORDER BY code LIMIT $2 OFFSET $3`, [q, limit, offset]);
  return { customers: rows, limit, offset };
});
