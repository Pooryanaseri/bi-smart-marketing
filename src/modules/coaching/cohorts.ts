import type { PoolClient } from 'pg';
import type { Plan } from './index';
import type { Component } from '../../lib/growth-components';
import { plusDays } from '../../lib/coaching.mjs';
import { toLatinDigits } from '../../lib/digits.mjs';
import { createHash, randomInt } from 'node:crypto';

type Buyer = {
  id: string;
  code: string;
  profits: number[];
  valid: boolean;
  stable: boolean;
  contaminated: boolean;
  priorToday: boolean;
};
export type Group = {
  allocation?: string[];
  minimum?: number;
  ids: string[];
  signature: string;
  start: string;
};
async function read(db: PoolClient, day: string, keys: string[], final: boolean) {
  const { rows } = await db.query<Buyer>(
    `
 WITH span AS (SELECT $1::date d,app.day_start($1::date-14) lo,
 app.day_start($1::date+case when $3 then 7 else 0 end) hi,
 (app.recording_check($1::date-14,$1::date+case when $3 then 6 else -1 end)->>'complete')::boolean stable),
 buyers AS MATERIALIZED(SELECT id,code,seller_id FROM public.customers
 WHERE seller_id=app.current_seller_id() AND (CASE WHEN $3 THEN id::text ELSE code END)=ANY($2::text[])),
 facts AS (SELECT i.customer_id,(i.purchased_at AT TIME ZONE app.business_tz())::date-s.d offset_day,i.net_profit,
 EXISTS(SELECT FROM public.invoice_items t WHERE t.seller_id=i.seller_id AND t.invoice_id=i.id)
 AND NOT EXISTS(SELECT FROM public.invoice_items t WHERE t.seller_id=i.seller_id AND t.invoice_id=i.id AND coalesce(t.cost_price,0)<=0) valid
 FROM public.v_valid_invoices i JOIN buyers b ON b.id=i.customer_id AND b.seller_id=i.seller_id CROSS JOIN span s
 WHERE i.status='completed' AND i.purchased_at>=s.lo AND i.purchased_at<s.hi)
 SELECT b.id,b.code,s.stable,
 EXISTS(SELECT FROM public.campaign_logs l JOIN public.campaigns c ON c.id=l.campaign_id AND c.seller_id=l.seller_id
 WHERE l.seller_id=b.seller_id AND l.customer_id=b.id AND l.status NOT IN ('failed','queued','suppressed')
 AND l.sent_at<s.hi AND l.sent_at+make_interval(days=>c.attribution_window_days)>s.lo) contaminated,
 EXISTS(SELECT FROM public.v_valid_invoices i WHERE i.seller_id=b.seller_id AND i.customer_id=b.id
 AND i.status='completed' AND i.purchased_at>=app.day_start(s.d) AND i.purchased_at<app.day_start(s.d+1)) AS "priorToday",
 coalesce(bool_and(f.valid),true) valid,
 array[coalesce(sum(f.net_profit) filter(where f.offset_day< -7),0),
 coalesce(sum(f.net_profit) filter(where f.offset_day between -7 and -1),0),
 coalesce(sum(f.net_profit) filter(where f.offset_day>=0),0)]::float8[] profits
 FROM buyers b CROSS JOIN span s LEFT JOIN facts f ON f.customer_id=b.id GROUP BY b.id,b.code,b.seller_id,s.stable,s.lo,s.hi,s.d`,
    [day, keys, final],
  );
  const map = new Map(rows.map((x) => [final ? x.id : x.code, x]));
  if (map.size !== keys.length || rows.length !== keys.length || keys.some((k) => !map.has(k))) return [];
  return keys.map((k) => map.get(k)!);
}
const signature = (rows: Buyer[]) =>
  createHash('sha256')
    .update(JSON.stringify(rows.map((b) => [b.id, ...b.profits.slice(0, 2)])))
    .digest('hex');
export function inspect(rows: Buyer[], final: boolean) {
  const n = rows.length / 2;
  if (!Number.isInteger(n) || n < 10 || new Set(rows.map((b) => b.id)).size !== rows.length)
    return 'دو گروه مستقل با کدهای معتبر لازم است.';
  if (rows.some((b) => !b.stable || !b.valid || !b.profits.every(Number.isFinite)))
    return 'ثبت فروش یا بهای خرید ناقص است.';
  if (rows.some((b) => b.contaminated)) return 'ارسال کمپین با بازه بررسی تداخل دارد.';
  if (!final && rows.some((b) => b.priorToday)) return 'یکی از افراد امروز پیش از تعیین گروه خرید کرده است.';
  const arms = [rows.slice(0, n), rows.slice(n)];
  for (const i of [0, 1]) {
    const totals = arms.map((g) => g.reduce((s, b) => s + b.profits[i], 0));
    if (
      Math.min(...totals) <= 0 ||
      arms.some(
        (g, k) =>
          g.filter((b) => b.profits[i] > 0).length < 5 || g.some((b) => b.profits[i] > totals[k] * 0.4),
      )
    )
      return 'خرید پایه در هر دو هفته باید بین دست‌کم پنج مشتری در هر گروه توزیع شده باشد.';
    if (Math.abs(totals[0] - totals[1]) > 0.2 * Math.min(...totals))
      return 'اختلاف سود پایه دو گروه بیش از ۲۰ درصد است.';
  }
  const changes = arms.map((g) => g.reduce((s, b) => s + b.profits[1] - b.profits[0], 0));
  if (
    Math.abs(changes[0] - changes[1]) >
    0.1 * Math.min(...arms.map((g) => g.reduce((s, b) => s + b.profits[0], 0)))
  )
    return 'روند سود دو گروه پیش از اجرا مشابه نیست.';
  return '';
}
export async function registerGroups(db: PoolClient, form: FormData, keys: string[], date: string) {
  const groups: Record<string, Group> = {},
    seen = new Set<string>();
  for (const key of keys) {
    const arms = ['test', 'control'].map((k) =>
      toLatinDigits(String(form.get('group_' + key + '_' + k) ?? ''))
        .trim()
        .split(/[،,\s]+/)
        .filter(Boolean),
    );
    const randomized = form.get('random_' + key) === 'yes';
    if (randomized && arms[1].length) throw new Error('برای تخصیص تصادفی فقط فهرست اول را پر کن.');
    if (randomized && arms[0].length % 2) throw new Error('تعداد افراد باید زوج باشد.');
    const minimum = Number(toLatinDigits(String(form.get('minimum_' + key) ?? '')).replace(/[,٬]/g, ''));
    if (randomized && (!Number.isSafeInteger(minimum) || minimum <= 0 || minimum > 1e13))
      throw new Error('حداقل سود ارزشمند پایلوت را پیش از اجرا ثبت کن.');
    if (randomized) {
      const ids = arms[0];
      for (let i = ids.length - 1; i > 0; i--) {
        const j = randomInt(i + 1);
        [ids[i], ids[j]] = [ids[j], ids[i]];
      }
      arms[1] = ids.splice(ids.length / 2);
    }
    const all = arms.flat();
    if (!all.length) continue;
    if (
      arms[0].length !== arms[1].length ||
      arms[0].length < 10 ||
      all.length + seen.size > 160 ||
      all.some((k) => k.length > 64)
    )
      throw new Error('گروه‌های هم‌اندازه با حداقل ده نفر در هر گروه و حداکثر ۱۶۰ نفر در کل ثبت کن.');
    const rows = await read(db, date, all, false);
    const issue = inspect(rows, false);
    if (issue) throw new Error(issue);
    for (const b of rows) {
      if (seen.has(b.id)) throw new Error('یک مشتری در دو اقدام یا گروه مشترک است.');
      seen.add(b.id);
    }
    groups[key] = {
      ...(randomized ? { allocation: all, minimum } : {}),
      ids: rows.map((b) => b.id),
      signature: signature(rows),
      start: date,
    };
  }
  return Object.keys(groups).length ? groups : undefined;
}
export async function checkGroups(db: PoolClient, plan: Plan, rows: Component[], through: string) {
  for (const row of rows) {
    const group = plan.groups?.[row.key];
    if (!group || !row.data) continue;
    delete row.interval;
    delete row.randomized;
    delete row.minimum;
    delete row.issue;
    const customers = await read(db, group.start, group.ids, true);
    const issue = inspect(customers, true);
    if (
      issue ||
      plan.started !== group.start ||
      plan.due !== plusDays(plan.started, 6) ||
      plan.due >= through ||
      signature(customers) !== group.signature
    ) {
      row.issue = issue || 'بازه یا داده پایه پس از پذیرش تغییر کرده است.';
      delete row.checked;
      delete row.net;
      continue;
    }
    const n = customers.length / 2;
    const sum = (offset: number, w: number) =>
      customers.slice(offset, offset + n).reduce((s, c) => s + c.profits[w], 0);
    Object.assign(row.data, { before: sum(0, 1), after: sum(0, 2), prior: sum(n, 1), control: sum(n, 2) });
    const { before, after, prior, control, cash, minutes } = row.data;
    row.net = after - before - (control - prior) - cash - minutes * (plan.minuteValue ?? 0);
    row.checked = n;
    if (group.allocation && group.minimum) {
      row.randomized = true;
      row.minimum = group.minimum;
      // Independent customer changes, original assignment, fixed costs. Never call a zero-variance sample conclusive.
      const variance = (arm: Buyer[]) => {
        const changes = arm.map((b) => b.profits[2] - b.profits[1]);
        const mean = changes.reduce((sum, x) => sum + x, 0) / n;
        return changes.reduce((s, x) => s + (x - mean) ** 2, 0) / (n - 1);
      };
      const se = Math.sqrt(n * (variance(customers.slice(0, n)) + variance(customers.slice(n))));
      if (n >= 30 && se > 0) row.interval = [Math.floor(row.net - 2.05 * se), Math.ceil(row.net + 2.05 * se)];
    }
  }
}
