import type { PoolClient } from 'pg';
import { isoToJalali } from '../../lib/jalali.mjs';

export type ContextRow = {
  channel: 'contacts' | 'addons';
  label: string;
  day: string;
  attempts: number;
  wins: number;
  late: number;
};
export function segmentEvidence(rows: ContextRow[], asOf: string) {
  const season = (date: string) => Math.floor((isoToJalali(date).jm - 1) / 3);
  const groups = new Map<
    string,
    {
      channel: ContextRow['channel'];
      label: string;
      w: number;
      n: number;
      wins: number;
      attempts: number;
      late: number;
      days: Set<string>;
    }
  >();
  for (const r of rows) {
    if (r.day >= asOf || r.wins > r.attempts || r.attempts < 1) continue;
    const age = (Date.parse(asOf) - Date.parse(r.day)) / 86400000;
    const weight = 2 ** (-age / 60) * (season(asOf) === season(r.day) ? 1 : 0.7);
    const id = r.channel + '/' + r.label;
    const g = groups.get(id) ?? {
      channel: r.channel,
      label: r.label,
      w: 0,
      n: 0,
      wins: 0,
      attempts: 0,
      late: 0,
      days: new Set<string>(),
    };
    g.days.add(r.day);
    g.w += r.wins * weight;
    g.n += r.attempts * weight;
    g.wins += r.wins;
    g.attempts += r.attempts;
    g.late += r.late;
    groups.set(id, g);
  }
  return [...groups.values()]
    .filter((g) => g.n >= 5 && g.days.size >= 3)
    .map((g) => ({
      channel: g.channel,
      label: g.label,
      days: g.days.size,
      attempts: g.attempts,
      wins: g.wins,
      late: g.late,
      rate: Math.round((100 * (1 + g.w)) / (2 + g.n)),
      strength: g.n,
    }))
    .sort((a, b) => b.strength - a.strength)
    .slice(0, 8);
}
// These are descriptive cohorts only. No person IDs leave the database.
// Follow each reached call until the next contact or seven days, whichever
// comes first. The most recent seven incomplete days are omitted for both arms.
export async function contextEvidence(db: PoolClient, today: string) {
  const rows = await db.query<ContextRow>(
    `WITH dates AS (SELECT app.day_start($1::date-180) lo,app.day_start($1::date-7) hi,app.day_start($1::date) cutoff),
 calls AS (SELECT l.seller_id,l.customer_id,l.called_at,l.outcome,
    lead(l.called_at) OVER(PARTITION BY l.seller_id,l.customer_id ORDER BY l.called_at,l.id) next_at
    FROM public.call_logs l,dates WHERE l.called_at>=lo AND l.called_at<cutoff),
 eligible AS (SELECT l.*, (l.called_at AT TIME ZONE app.business_tz())::date d FROM calls l,dates WHERE l.called_at<hi),
 observed AS (SELECT 'contacts' channel, e.d,
  (CASE WHEN EXISTS(SELECT FROM public.v_valid_invoices v WHERE v.seller_id=e.seller_id AND v.customer_id=e.customer_id AND v.status='completed' AND v.purchased_at<e.called_at)
   THEN 'خریدار قبلی' ELSE 'بدون خرید ثبت‌شده قبلی' END)|| (CASE WHEN extract(hour from e.called_at AT TIME ZONE app.business_tz())<14 THEN ' پیش از ساعت ۱۴' ELSE ' از ساعت ۱۴' END) label,
  coalesce(b.t<app.day_start(e.d+1),false) win,coalesce(b.t>=app.day_start(e.d+1),false) late
  FROM eligible e LEFT JOIN LATERAL (
   SELECT min(i.purchased_at) t FROM public.v_valid_invoices i WHERE i.status='completed' AND i.customer_id=e.customer_id AND i.seller_id=e.seller_id
   AND i.purchased_at>=e.called_at AND i.purchased_at<least(app.day_start(e.d+7),e.next_at)
   AND NOT EXISTS(SELECT FROM public.campaign_logs m JOIN public.campaigns c ON c.id=m.campaign_id AND c.seller_id=m.seller_id WHERE m.seller_id=i.seller_id AND m.customer_id=e.customer_id AND m.sent_at<=i.purchased_at AND m.sent_at+make_interval(days=>c.attribution_window_days)>i.purchased_at AND m.status NOT IN ('failed','queued','suppressed'))
  ) b ON e.outcome NOT IN ('no_answer','wrong_number')
 UNION ALL
 SELECT 'addons',(a.created_at AT TIME ZONE app.business_tz())::date, p.name||' · '||coalesce(p.sku,''),
 (a.accepted AND EXISTS(SELECT FROM public.v_valid_invoices i JOIN public.invoice_items it ON it.invoice_id=i.id AND it.seller_id=i.seller_id WHERE i.id=a.invoice_id AND i.seller_id=a.seller_id AND it.product_id=a.product_id AND i.status='completed' AND i.purchased_at<hi)),false
 FROM public.till_addons a JOIN public.products p ON p.seller_id=a.seller_id AND p.id=a.product_id,dates WHERE a.created_at>=lo AND a.created_at<hi)
 SELECT channel,label,d::text AS "day",count(*)::int attempts,count(*) FILTER(WHERE win)::int wins,count(*) FILTER(WHERE late)::int late
 FROM observed GROUP BY channel,label,d`,
    [today],
  );
  return segmentEvidence(rows.rows, today);
}
