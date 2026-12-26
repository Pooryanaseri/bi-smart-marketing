import type { PoolClient } from 'pg';
import { wilson } from '../../lib/acquisition-plan.ts';
type Arm = { views: number; forms: number; sent: number; mature: number; buyers: number };
export function winner(a: Arm, b: Arm) {
  if (Math.min(a.mature, b.mature) < 50 || a.buyers + b.buyers < 10) return null;
  const x = wilson(a.mature, a.buyers),
    y = wilson(b.mature, b.buyers);
  return x.lo > y.hi ? 'a' : y.lo > x.hi ? 'b' : null;
}
export async function experiments(db: PoolClient) {
  const rows = (
    await db.query<
      Arm & {
        id: string;
        title: string;
        alternate: string | null;
        arm: string;
        active: boolean;
        category: string;
        channel: string;
      }
    >(`
 with visits as (
 select h.id,h.window_days,h.title,h.alternate,h.active,h.category,h.channel,v.arm,v.started,v.opened,q.id inquiry,q.created_at,
 v.started+make_interval(days=>h.window_days)<=now() mature,
 row_number() over(partition by q.customer_id order by v.started,v.page) rn,q.customer_id
 from public.hub_visits v join public.hub_pages h on h.id=v.page
 left join public.inquiries q on q.id=v.inquiry_id
 ), sales as (select customer_id,min(purchased_at) bought from public.v_valid_invoices
 where status='completed' and purchased_at<=now() group by customer_id)
 select id,title,alternate,active,category,channel,arm,count(*)::int views,count(*) filter(where opened)::int forms,
 count(inquiry)::int sent,count(*) filter(where mature)::int mature,
 count(*) filter(where mature and rn=1 and bought>=created_at and bought<started+make_interval(days=>window_days))::int buyers
 from visits left join sales using(customer_id) group by id,title,alternate,active,category,channel,arm order by id,arm`)
  ).rows;
  const pages = [...new Set(rows.map((x) => x.id))].map((id) => {
    const arms = rows.filter((x) => x.id === id),
      a = arms.find((x) => x.arm === 'a'),
      b = arms.find((x) => x.arm === 'b');
    const best = a && b ? winner(a, b) : null;
    return { id, arms, best, headline: best === 'a' ? a!.title : best === 'b' ? b!.alternate : null };
  });
  return pages;
}
