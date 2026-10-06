import { api, ApiError, asOfParam } from '@/lib/api';

/** GET /api/v1/analytics/profitability?as_of=&days= — sales and net profit after discount and wallet cost (valid invoices only). */
export const GET = api(async ({ req, db }) => {
  const asOf = asOfParam(req);
  const days = Number(req.nextUrl.searchParams.get('days') ?? 30);
  if (!Number.isInteger(days) || days < 1 || days > 366) throw new ApiError(422, 'invalid_request', 'days بین ۱ و ۳۶۶ است.');
  const { rows } = await db.query('SELECT public.sales_summary($1::date, $2) AS s', [asOf, days]);
  return { as_of: asOf, summary: rows[0].s };
});
