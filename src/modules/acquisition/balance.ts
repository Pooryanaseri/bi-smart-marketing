import { launch } from './launch.ts';
import type { PoolClient } from 'pg';
type Window = { people: number; sales: number; profit: number | null };
export function balance(periods: Window[], sales: number | null, profit: number | null) {
  const supported = periods.length === 3 && periods.every((p) => p.people >= 3);
  const typical = (key: 'sales' | 'profit') =>
    supported && periods.every((p) => p[key] != null)
      ? periods.map((p) => Number(p[key])).sort((a, b) => a - b)[1]
      : null;
  const revenue = typical('sales'),
    gain = typical('profit');
  const gap = (goal: number | null, capacity: number | null) =>
    goal == null || goal === 0 ? 0 : capacity == null ? null : Math.max(0, goal - capacity);
  const rest = gap(sales, revenue),
    net = gap(profit, gain);
  return {
    hasGoal: sales != null || profit != null,
    revenue,
    gain,
    rest,
    net,
    covered: rest === 0 && net === 0 && (sales != null || profit != null),
  };
}
export async function evidence(
  db: PoolClient,
  day: string,
  duration: number,
  sales: number | null,
  profit: number | null,
) {
  const { w: windowDays, mode } = (
    await db.query<{ w: number; mode: string }>(
      "select app.purchase_window($1::date) w,app.growth_model($1::date)->>'mode' mode",
      [day],
    )
  ).rows[0];
  const days = Math.max(1, Math.min(365, duration));
  const periods = (
    await db.query<Window>(
      `with spans as (
 select j,app.day_start($1::date-j*$2::int) a,app.day_start($1::date-(j-1)*$2::int) z from generate_series(1,3) j
 ), valid as materialized (
 select v.id,v.customer_id,v.purchased_at,v.subtotal-v.discount_amount cash,v.net_profit,
 min(v.purchased_at) over(partition by v.customer_id) first_at
 from public.v_valid_invoices v join public.customers c on c.id=v.customer_id and c.erased_at is null
 where v.status='completed' and v.purchased_at<app.day_start($1::date))
 select count(distinct customer_id)::int people,coalesce(sum(cash),0)::float8 sales,
 case when count(v.id)>0 and bool_and(net_profit is not null and exists(select from public.invoice_items i where i.invoice_id=v.id)
 and not exists(select from public.invoice_items i where i.invoice_id=v.id and coalesce(i.cost_price,0)<=0)) then sum(net_profit)::float8 end profit
 from spans left join valid v on v.first_at<a and v.purchased_at>=a and v.purchased_at<z group by j order by j`,
      [day, days],
    )
  ).rows;
  const rates = (
    await db.query<{
      views: number;
      sent: number;
      leads: number;
      won: number;
      waiting: number;
      near: number;
      face: number | null;
    }>(
      `with cohort as (
 select distinct on(q.customer_id) q.customer_id,q.created_at t
 from public.inquiries q join public.customers c on c.id=q.customer_id and c.erased_at is null
 where q.created_at>=app.day_start($1::date-90-$2::int) and q.created_at<app.day_start($1::date-$2::int)
 order by q.customer_id,q.created_at), orders as (select customer_id,min(purchased_at) b from public.v_valid_invoices where status='completed' and purchased_at<app.day_start($1::date) group by customer_id)
 select count(*)::int leads,count(*) filter(where b<t+make_interval(days=>$2::int))::int won,
 (select count(*)::int from public.v_acquisition_followup f join public.hub_contacts h on h.inquiry_id=f.id left join orders o on o.customer_id=f.customer_id
 where o.b is null and f.stage<>'lost' and h.decision_on between $1::date and $1::date+least(6,$3::int-1)) near,
 (select sum(h.deal)::float8 from public.v_acquisition_followup f join public.hub_contacts h on h.inquiry_id=f.id left join orders o on o.customer_id=f.customer_id
 where o.b is null and f.stage<>'lost' and h.decision_on between $1::date and $1::date+least(6,$3::int-1)) face,
 (select count(distinct f.customer_id)::int from public.v_acquisition_followup f where f.pending and f.due<=$1::date and f.stage<>'lost' and not exists(select from public.v_valid_invoices v where v.customer_id=f.customer_id and v.status='completed' and v.purchased_at<=now())) waiting,
 (select count(*)::int from public.hub_visits where started>=app.day_start($1::date-90) and started<app.day_start($1::date)) views,
 (select count(inquiry_id)::int from public.hub_visits where started>=app.day_start($1::date-90) and started<app.day_start($1::date)) sent
 from cohort left join orders using(customer_id) where b is null or b>=t`,
      [day, windowDays, days],
    )
  ).rows[0];
  const ratio = (n: number, d: number, min: number) =>
    d >= min && n * 100 >= d && n <= d ? Math.floor((n * 100) / d) : -1;
  const counter = (
    await db.query<{ product: string; reason: string; total: number }>(
      `select coalesce(p.name,q.product_text) product,q.outcome reason,count(*)::int total from public.inquiries q left join public.products p on p.id=q.product_id where q.channel='in_store' and q.customer_id is null and q.created_at>=app.day_start($1::date-29) and q.created_at<app.day_start($1::date+1) and q.status<>'converted' and q.outcome<>'bought' group by 1,2 order by 3 desc,1,2 limit 4`,
      [day],
    )
  ).rows;
  return {
    ...capacityByMode(mode, periods, sales, profit),
    periods,
    days,
    windowDays,
    rates,
    counter,
    contact: ratio(rates.sent, rates.views, 30),
    convert: ratio(rates.won, rates.leads, 15),
  };
}
export async function readBalance(
  db: PoolClient,
  day: string,
  g: {
    revenue: { target: number | null; actual: number };
    goal: { target: number } | null;
    profit_so_far: number;
    days_total: number;
    days_elapsed: number;
  },
) {
  const trial = g.revenue.target == null ? await launch(db, day) : null;
  const active = trial && !trial.expired ? trial : null;
  const data = await evidence(
    db,
    day,
    active ? active.left : g.days_total - g.days_elapsed + 1,
    g.revenue.target ? Math.max(0, g.revenue.target - g.revenue.actual) : (active?.gap ?? null),
    g.goal ? Math.max(0, g.goal.target - g.profit_so_far) : null,
  );
  return { ...data, trial, active };
}

// Never finance today's target from uncommitted repeat revenue on a long sales cycle.
export function capacityByMode(mode: string, periods: Window[], sales: number | null, profit: number | null) {
  const individual = ['project', 'once', 'rare'].includes(mode);
  const estimate = balance(periods, sales, profit);
  if (!individual) return { ...estimate, individual };
  return {
    ...estimate,
    individual,
    revenue: null,
    gain: null,
    rest: sales ?? 0,
    net: profit ?? 0,
    covered: estimate.hasGoal && (sales ?? 0) === 0 && (profit ?? 0) === 0,
  };
}
