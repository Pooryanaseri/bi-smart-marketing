import type { PoolClient } from 'pg';

export async function history(db:PoolClient,id:string,url:string,offset:number) {
  // Fetch one page only. Price observations stay in their original ledger.
  return (await db.query(`
    SELECT * FROM (
      (SELECT id,occurred,origin,item,link,price,tags FROM public.market_events
         WHERE seller_id=app.current_seller_id() AND source_id=$1 ORDER BY occurred DESC,id DESC LIMIT $3)
      UNION ALL
      (SELECT o.id,o.observed_at,'checked',p.name,t.source_url,
        o.price/(CASE WHEN t.currency='IRR' THEN 10 ELSE 1 END),jsonb_build_object('availability',o.availability)
       FROM public.competitor_tracking t JOIN public.competitor_price_observations o
        ON t.id=o.tracking_id AND t.seller_id=o.seller_id
       JOIN public.products p ON p.id=t.product_id AND p.seller_id=t.seller_id
       WHERE t.seller_id=app.current_seller_id() AND t.source_url=$2 ORDER BY o.observed_at DESC,o.id DESC LIMIT $3)
    ) h ORDER BY occurred DESC,id DESC LIMIT 11 OFFSET $4`,[id,url,offset+11,offset])).rows;
}

export async function activity(db:PoolClient,id:string,day:string) {
  const counts=(await db.query(`
    WITH target AS (SELECT DISTINCT t.product_id FROM public.market_sources s
      JOIN public.competitor_tracking t ON t.seller_id=s.seller_id AND t.source_url=s.url
      WHERE s.id=$1 AND t.status='active' AND t.source<>'manual'),
    windows AS (SELECT n,app.day_start($2::date-14*(n+1)) lo,app.day_start($2::date-14*n) hi FROM generate_series(0,1) n)
    SELECT n,coalesce((app.recording_check($2::date-14*(n+1),$2::date-14*n-1)->>'complete')::boolean,false) AS complete,
      (SELECT count(DISTINCT (v.purchased_at AT TIME ZONE app.business_tz())::date)::int
       FROM public.v_valid_invoices v WHERE v.status='completed' AND v.purchased_at>=lo AND v.purchased_at<hi) AS days,
      (SELECT coalesce(sum(e.quantity),0)>0 FROM public.inventory_events e JOIN target USING(product_id)
       WHERE e.seller_id=app.current_seller_id() AND e.occurred_at<hi) AS stocked,
      (SELECT count(*)::int FROM public.inquiries i JOIN target USING(product_id)
       WHERE i.created_at>=lo AND i.created_at<hi AND i.status='open' AND i.outcome<>'bought') AS pending,
      (SELECT count(*)::int FROM public.inquiries i JOIN target t USING(product_id)
      WHERE i.created_at>=lo AND i.created_at<hi AND i.status='closed' AND i.outcome<>'bought') missed,
      (SELECT coalesce(sum(it.quantity),0)::float8 FROM public.v_valid_invoices v JOIN public.invoice_items it
        ON it.invoice_id=v.id AND it.seller_id=v.seller_id JOIN target t USING(product_id)
        WHERE v.status='completed' AND v.purchased_at>=lo AND v.purchased_at<hi) sold
    FROM windows WHERE (SELECT count(*) FROM target)=1 ORDER BY n`,[id,day])).rows;
  return counts.length===2 ? counts : null;
}

export async function outcomes(db:PoolClient,id:string) {
  return (await db.query(`SELECT state,body->>'action' action,body->'result'->>'outcome' outcome,
    body->'result'->>'success' measure,body->'result'->>'cost' cost,body->'result'->>'revenue' revenue
    FROM public.coach_reviews WHERE kind='plan' AND seller_id=app.current_seller_id()
      AND body->'market'->>'id'=$1 ORDER BY modified DESC LIMIT 5`,[id])).rows;
}
