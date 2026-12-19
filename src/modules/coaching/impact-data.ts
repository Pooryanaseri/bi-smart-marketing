import type { PoolClient } from 'pg';
import type { Plan } from './index';
import type { SalesDay } from '../../lib/growth-impact';
import { evaluate, historical } from '../../lib/growth-impact.ts';
import { plusDays } from '../../lib/coaching.mjs';

export async function impactDays(db: PoolClient, from: string, to: string, counter: string) {
  const rows = await db.query<SalesDay & { recorded: boolean }>(
    `
 WITH limits AS (SELECT app.day_start($1::date) lo,app.day_start($2::date+1) hi,app.recording_check($1::date,$2::date) quality),
 days AS (SELECT $1::date+n d FROM generate_series(0,$2::date-$1::date) n),
 receipts AS (SELECT (i.purchased_at AT TIME ZONE app.business_tz())::date d,sum(i.subtotal-i.discount_amount) sales,sum(i.net_profit) profit,
 count(*) orders,count(i.customer_id) identified,sum(i.discount_amount) discount,
 bool_and(EXISTS(SELECT FROM public.invoice_items it WHERE it.invoice_id=i.id AND it.seller_id=i.seller_id)
 AND NOT EXISTS(SELECT FROM public.invoice_items it WHERE it.invoice_id=i.id AND it.seller_id=i.seller_id AND coalesce(it.cost_price,0)<=0)) valid
 FROM public.v_valid_invoices i,limits WHERE i.status='completed' AND i.purchased_at>=lo AND i.purchased_at<hi GROUP BY 1),
 acts AS (SELECT (v.t AT TIME ZONE app.business_tz())::date d,count(*) events FROM limits,(
 SELECT called_at t FROM public.call_logs WHERE $3='contacts' UNION ALL
 SELECT created_at t FROM public.till_addons WHERE $3='addons' UNION ALL
 SELECT followed_up_at t FROM public.inquiries WHERE $3='followup') v WHERE v.t>=lo AND v.t<hi GROUP BY 1),
 marketing AS (SELECT (sent_at AT TIME ZONE app.business_tz())::date d,count(*) promo FROM public.campaign_logs,limits WHERE sent_at>=lo AND sent_at<hi AND status NOT IN ('failed','queued','suppressed') GROUP BY 1)
 SELECT d::text AS date, coalesce(sales,0)::float8 sales,coalesce(profit,0)::float8 profit,coalesce(orders,0)::int orders,
 coalesce(identified,0)::int identified,coalesce(discount,0)::float8 discount,coalesce(valid,true) valid,
 coalesce(events,0)::int events,coalesce(promo,0)::int promo,(quality->>'complete')::boolean recorded
 FROM days LEFT JOIN receipts USING(d) LEFT JOIN acts USING(d) LEFT JOIN marketing USING(d) CROSS JOIN limits ORDER BY d`,
    [from, to, counter],
  );
  return rows.rows;
}
export async function measureImpact(
  db: PoolClient,
  a: Plan,
  closedThrough: string,
  cost?: number,
  disrupted = false,
  adhered = false,
) {
  const x = a.experiment;
  const end = x ? plusDays(x.start, 27) : a.due < closedThrough ? a.due : closedThrough;
  const start = x?.start ?? plusDays(a.started, -28);
  const rows = closedThrough < (x ? end : a.started) ? [] : await impactDays(db, start, end, a.counter ?? '');
  const recorded = rows.length > 0 && rows[0].recorded;
  return x
    ? evaluate(x, rows, closedThrough, recorded, disrupted, adhered)
    : historical(rows, a.started, end, recorded, cost, disrupted);
}
