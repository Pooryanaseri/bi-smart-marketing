import type { PoolClient } from 'pg';
type History = {
  segment: string;
  won: boolean;
  repeat: boolean;
  gain: number | null;
  sale: number | null;
  stamp: number;
};
function groups(rows: History[]) {
  const map = new Map<string, History[]>();
  for (const x of rows) {
    const a = map.get(x.segment) ?? [];
    a.push(x);
    map.set(x.segment, a);
  }
  return map;
}
const rate = (a: History[]) => a.filter((x) => x.won).length / a.length;
export function validate(rows: History[]) {
  // Forward holdout with a seven-day embargo. No updated outcomes or follow-up stages as predictors.
  const cut = rows[Math.floor(rows.length * 0.75)]?.stamp;
  const train = rows.filter((x) => x.stamp < cut - 604800),
    test = rows.filter((x) => x.stamp >= cut);
  if (
    train.length < 120 ||
    test.length < 40 ||
    Math.min(
      ...[train, test].map((a) => Math.min(a.filter((x) => x.won).length, a.filter((x) => !x.won).length)),
    ) < 10
  )
    return null;
  const baseline = rate(train),
    g = groups(train);
  let base = 0,
    error = 0,
    covered = 0;
  for (const x of test) {
    const a = g.get(x.segment) ?? [],
      y = Number(x.won);
    const p = a.length >= 25 ? (a.length * rate(a) + 20 * baseline) / (a.length + 20) : baseline;
    if (a.length >= 25) covered++;
    base += (baseline - y) ** 2;
    error += (p - y) ** 2;
  }
  if (covered < test.length * 0.6 || error >= base * 0.95) return null;
  return { g, baseline, n: test.length, error: error / test.length, base: base / test.length };
}
export function estimate(model: ReturnType<typeof validate>, segment: string, cost: number) {
  const a = model?.g.get(segment);
  if (!model || !a || a.length < 25) return null;
  const winners = a.filter((x) => x.won);
  if (winners.length < 5 || a.length - winners.length < 5) return null;
  const p = (winners.length + 20 * model.baseline) / (a.length + 20);
  const mean = (key: 'sale' | 'gain') => winners.reduce((sum, x) => sum + Number(x[key]), 0) / winners.length;
  return {
    p,
    size: a.length,
    value: Math.round(mean('sale')),
    repeat: winners.filter((x) => x.repeat).length / winners.length,
    expected: winners.some((x) => x.gain == null) ? null : Math.round(p * mean('gain') - cost),
  };
}
export type Lead = {
  budget?: number | null;
  deal?: number | null;
  decision?: string | null;
  proposal?: string | null;
  occasion?: keyof typeof import('../acquisition/adaptive.ts').occasions | null;
  barrier?: import('./commerce.ts').Barrier | null;
  alternative?: string | null;
  customer_id: string;
  id: string;
  code: string;
  stage: string;
  outcome: string;
  interest: number;
  consent: boolean;
  score: number;
  segment: string;
  age: number;
  contact_hour: number;
  product: string;
  stock: boolean | null;
  pending: boolean;
  next_day: string;
};
export async function rank(db: PoolClient, leads: Lead[], day: string, cost: number, longCycle = false) {
  const rows = longCycle
    ? []
    : (
        await db.query<History>(`with first_ask as (
 select distinct on(q.customer_id) q.customer_id,q.channel||'/'||q.asked segment,q.created_at
 from public.inquiries q join public.customers c on c.id=q.customer_id and c.erased_at is null
 order by q.customer_id,q.created_at,q.id),
 invoices as (select v.customer_id,v.id,v.purchased_at,v.net_profit,v.subtotal-v.discount_amount sale,
 row_number() over(partition by v.customer_id order by v.purchased_at,v.id) rn,
 lead(v.purchased_at) over(partition by v.customer_id order by v.purchased_at,v.id) next_at
 from public.v_valid_invoices v where v.status='completed' and v.purchased_at<=now())
 select q.segment,extract(epoch from q.created_at)::float8 stamp,coalesce(i.purchased_at<q.created_at+interval '7 days',false) won,
 coalesce(i.next_at<q.created_at+interval '30 days',false) repeat,i.sale::float8 sale,
 case when exists(select from public.invoice_items t where t.invoice_id=i.id)
 and not exists(select from public.invoice_items t where t.invoice_id=i.id and coalesce(t.cost_price,0)<=0) then i.net_profit::float8 end gain
 from first_ask q left join invoices i on i.customer_id=q.customer_id and i.rn=1
 where q.created_at between now()-interval '395 days' and now()-interval '30 days'
 and (i.id is null or i.purchased_at>=q.created_at) order by q.created_at`)
      ).rows;
  const model = longCycle ? null : validate(rows);
  const enriched = leads.map((x) => {
    const overdue = x.next_day < day,
      active = x.stage !== 'lost' && x.pending && x.next_day <= day;
    const prediction =
      active && Number(x.interest) === 1 && Number(x.age) >= 0 && Number(x.age) < 7
        ? estimate(model, x.segment, cost)
        : null;
    const risk = overdue || x.outcome === 'too_expensive' || x.stock === false;
    const score =
      Number(x.score) +
      (x.decision && x.decision <= day ? 15 : 0) +
      (x.deal && x.budget ? (x.deal <= x.budget ? 5 : -5) : 0) +
      (risk ? 5 : 0) +
      (prediction
        ? Math.round(30 * prediction.p) +
          (prediction.expected == null
            ? 0
            : Math.round(20 * Math.tanh(prediction.expected / Math.max(1, prediction.value * 0.1)))) +
          Math.round(10 * prediction.repeat)
        : 0);
    return { ...x, score, prediction, risk, active };
  });
  return {
    leads: enriched.sort(
      (a, b) =>
        Number(b.active) - Number(a.active) ||
        (a.active
          ? b.score - a.score ||
            (a.decision ?? '9999').localeCompare(b.decision ?? '9999') ||
            Number(b.deal ?? 0) - Number(a.deal ?? 0)
          : 0),
    ),
    validation: model ? { n: model.n, error: model.error, base: model.base } : null,
  };
}
