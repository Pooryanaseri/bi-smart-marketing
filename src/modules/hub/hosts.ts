import type { PoolClient } from 'pg';
import { failed, outlets, type Route, type Trial, type Offer, createRoute } from './routes.ts';
import { draft, type Issue } from '../studio/brief.ts';
import type { Product } from '../studio/copy.ts';
export const stages = {
  candidate: 'در حال بررسی',
  asked: 'در انتظار پاسخ',
  agreed: 'اجازه معرفی دارم',
  declined: 'رد شده',
};
export type Host = {
  id: string;
  route: Route;
  stage: keyof typeof stages;
  label: string;
  due: string | null;
  note: string;
};
export async function hosts(db: PoolClient) {
  return (
    await db.query<Host>(
      "select id,label,route,stage,due::text,note from public.outreach_hosts order by (stage='declined'),due nulls last,updated_at desc",
    )
  ).rows;
}
export async function remember(
  db: PoolClient,
  id: string,
  route: string,
  label: string,
  stage: string,
  due: string,
  note: string,
) {
  if (!Object.hasOwn(stages, stage) || note.length > 160 || (due && !/^\d{4}-\d{2}-\d{2}$/.test(due)))
    return false;
  const args = [stage, stage === 'declined' ? null : due || null, note];
  if (id)
    return !!(
      await db.query(
        'update public.outreach_hosts set stage=$1,due=$2,note=$3,updated_at=now() where id=$4',
        [...args, id],
      )
    ).rowCount;
  if (!Object.hasOwn(outlets, route) || label.trim().length < 2 || label.length > 80) return false;
  return !!(
    await db.query(
      'insert into public.outreach_hosts(stage,due,note,route,label) values($1,$2,$3,$4,$5) on conflict do nothing',
      [...args, route, label.trim()],
    )
  ).rowCount;
}
export function readyHost(list: Host[], history: Trial[]) {
  return list.find(
    (x) =>
      x.stage === 'agreed' &&
      !history.some((t) => t.route === x.route && t.outlet.toLowerCase() === x.label.toLowerCase()),
  );
}
export async function prepare(
  db: PoolClient,
  host: string,
  product: string,
  issue: Issue,
  days: number,
  offer?: Offer,
) {
  const row = (
    await db.query<Host>("select * from public.outreach_hosts where id=$1 and stage='agreed' for update", [
      host,
    ])
  ).rows[0];
  return row ? createRoute(db, product, issue, row.route, row.label, days, offer) : null;
}
export function kit(
  products: Product[],
  demand: { product: string; reason: string; total: number }[],
  issue: Issue,
  history: Trial[],
) {
  const score = (p: Product) => {
    const rows = history.filter((t) => t.focus_product === p.id && t.posted_at);
    const seen = demand.filter((d) => d.product === p.name).reduce((a, d) => a + d.total, 0);
    return (
      4 * Math.min(10, seen) +
      Math.min(5, Number(p.stock)) +
      Math.min(
        10,
        rows.reduce((n, t) => n + t.newcomers, 0),
      ) -
      (rows.some((t) => t.pending) ? 15 : 0)
    );
  };
  const p = products
    .filter(
      (p) =>
        history
          .filter(
            (t) =>
              t.focus_product === p.id &&
              t.posted_at &&
              t.days <= 180 &&
              !t.pending &&
              t.days >= (t.window_days ?? 14),
          )
          .slice(0, 2)
          .filter(failed).length < 2,
    )
    .sort((a, b) => score(b) - score(a))[0];
  if (!p) return null;
  const need = demand.find((x) => x.product === p.name);
  const kind = need?.reason === 'too_expensive' ? 'compare' : need?.reason === 'thinking' ? 'trust' : issue;
  const older = history.filter((t) => t.focus_product === p.id && t.posted_at && t.buyers > 0);
  const days = older.length
    ? Math.max(...older.map((t) => t.window_days ?? 14))
    : /طلا|جواهر|مبل|اقساط|فرش/.test(p.category + p.name)
      ? 30
      : 14;
  const brief = draft(kind, p, products, 'instagram', '');
  if (!brief) return null;
  return {
    p,
    kind,
    days,
    brief,
    why: need
      ? need.total.toLocaleString('fa-IR') + ' درخواست بدون خرید برای همین کالا'
      : 'کالای موجود با قیمت بالاتر از بهای ثبت‌شده، برای معرفی بدون تخفیف',
  };
}
