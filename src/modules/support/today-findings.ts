import type { PoolClient } from 'pg';

// The home page only needs a visible record count and the next review.
// Keep private text and unrelated history out of the home query.
export async function todayFindings(db: PoolClient, day: string) {
  const {
    rows: [schema],
  } = await db.query("SELECT to_regclass('public.business_findings') IS NOT NULL available");
  if (!schema.available) return null;
  const {
    rows: [status],
  } = await db.query<{
    actions: { id: string; action: string; person: string }[];
    started: boolean;
    count: number;
    id: string | null;
    title: string | null;
    due: string | null;
  }>(
    `
    WITH due AS (
      SELECT id, body->>'title' title, body->>'due' due,
             (body->>'severity')::int + (body->>'urgency')::int priority
      FROM public.business_findings
      WHERE seller_id=app.current_seller_id() AND body->>'stage' IN ('open','doing')
        AND nullif(body->>'due','') <= $1::text
    )
    SELECT EXISTS(SELECT FROM public.business_findings WHERE seller_id=app.current_seller_id())
        OR EXISTS(SELECT FROM public.store_interviews WHERE seller_id=app.current_seller_id()) AS started,
      coalesce((select json_agg(json_build_object('id',id,'action',body->>'action','person',body->>'person') order by saved desc,id)
        from public.business_findings where seller_id=app.current_seller_id() and body->>'stage'='doing'
        and body->>'actionDay'=$1::text and nullif(body->>'action','') is not null),'[]'::json) actions,
      totals.count, first_due.id, first_due.title, first_due.due
    FROM (SELECT count(*)::int AS count FROM due) totals
    LEFT JOIN (SELECT * FROM due ORDER BY due,priority DESC,id LIMIT 1) first_due ON true`,
    [day],
  );
  return status;
}
