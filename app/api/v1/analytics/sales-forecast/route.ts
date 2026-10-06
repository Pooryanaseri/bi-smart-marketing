import { api, ApiError, asOfParam } from '@/lib/api';
import { getForecastAccuracy, getLatestForecast, getRestockSignals, type Scope } from '@/modules/forecast';

/** GET /api/v1/analytics/sales-forecast?scope=seller|category|product&as_of= — the latest weekly forecast with its backtest evidence, restock signals and live accuracy. */
export const GET = api(async ({ req, db }) => {
  const asOf = asOfParam(req);
  const scope = req.nextUrl.searchParams.get('scope');
  if (scope && !['seller', 'category', 'product'].includes(scope)) throw new ApiError(422, 'invalid_request', 'scope یکی از seller، category، product است.');
  const run = await getLatestForecast(db, asOf, (scope ?? undefined) as Scope | undefined);
  return { as_of: asOf, forecast: run, restock_signals: await getRestockSignals(db, asOf), accuracy: await getForecastAccuracy(db, asOf),
           method: 'rolling-origin backtest of moving average / damped Holt / seasonal ratio; 80% band from backtest errors' };
});
