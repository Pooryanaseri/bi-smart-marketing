import { api, ApiError, asOfParam } from '@/lib/api';
import { getKpiSummary } from '@/modules/kpi';

/** GET /api/v1/analytics/kpi?as_of=&days= — PDF §18 KPIs, each with definition and evidence (or why it is unavailable). */
export const GET = api(async ({ req, db }) => {
  const days = Number(req.nextUrl.searchParams.get('days') ?? 30);
  if (!Number.isInteger(days) || days < 1 || days > 366) throw new ApiError(422, 'invalid_request', 'days بین ۱ و ۳۶۶ است.');
  return { kpi: await getKpiSummary(db, asOfParam(req), days) };
});
