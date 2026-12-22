import { capacity } from '../../lib/growth-strategy.ts';
import type { PoolClient } from 'pg';
import { outlook, type Datum } from '../../lib/growth-forecast.ts';
export async function forecastForGoal(db: PoolClient, today: string) {
  const result = await db.query<Datum>(
    `WITH daily AS (
 SELECT (i.purchased_at AT TIME ZONE app.business_tz())::date d, count(*)::int orders,
 sum(i.subtotal-i.discount_amount)::float8 sales,sum(i.net_profit)::float8 profit,
 bool_and(EXISTS(SELECT FROM public.invoice_items it WHERE it.seller_id=i.seller_id AND it.invoice_id=i.id)
 AND NOT EXISTS(SELECT FROM public.invoice_items it WHERE it.seller_id=i.seller_id AND it.invoice_id=i.id AND coalesce(it.cost_price,0)<=0)) valid
 FROM public.v_valid_invoices i WHERE i.status='completed' AND i.purchased_at>=app.day_start($1::date-140) AND i.purchased_at<app.day_start($1::date) GROUP BY 1)
 SELECT d::text date,coalesce(orders,0) orders,coalesce(sales,0) sales,coalesce(profit,0) profit,coalesce(valid,true) valid,
 EXISTS(SELECT FROM public.events_calendar e WHERE e.type='holiday' AND d BETWEEN e.event_date AND coalesce(e.end_date,e.event_date)) holiday
 FROM (SELECT $1::date+n d FROM generate_series(-140,6)n) calendar LEFT JOIN daily USING(d) ORDER BY d`,
    [today],
  );
  const settings = (
    await db.query(
      "SELECT public.forecast_calendar_settings() c, (app.recording_check($1::date-91,$1::date-1)->>'complete')::boolean ok",
      [today],
    )
  ).rows[0];
  const cfg = settings.c;
  return {
    capacity: capacity(result.rows, today, settings.ok),
    ...outlook(result.rows, today, {
      touristMonths: cfg.tourist_months,
      paydayFromDay: cfg.payday_from_day,
      subsidyDay: cfg.subsidy_day,
    }),
  };
}
