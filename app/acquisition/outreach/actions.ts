'use server';
import { getSessionClaims } from '@/lib/auth';
import { analyticsAsOf, businessToday } from '@/lib/as-of';
import { withTenant } from '@/lib/db';
import { integer } from '@/lib/acquisition-plan';
import { remember, prepare } from '@/modules/hub/hosts';
import { context, share, winner } from '@/modules/hub/commerce';
import { results, revise, createRoute, type Route } from '@/modules/hub/routes';
import type { Issue } from '@/modules/studio/brief';
import { redirect } from 'next/navigation';
import { revalidatePath } from 'next/cache';
const path = '/acquisition/outreach';
export async function save(form: FormData) {
  const c = await getSessionClaims(path);
  if (c?.seller_role !== 'owner') redirect('/');
  const v = (key: string) => String(form.get(key) ?? '').trim();
  if (businessToday() !== analyticsAsOf()) redirect(path + '?result=readonly');
  const state = await withTenant(c, async (db) => {
    const op = v('op'),
      id = v('id');
    if (op === 'withdraw') {
      await share(db, '');
      return 'saved#learn';
    }
    if (op === 'contribute' && v('consent') === 'yes') {
      const ctx = await context(db);
      if (!ctx.trade || ctx.trade === 'other') return 'invalid';
      await share(db, ctx.trade, winner(await results(db)));
      return 'saved#learn';
    }
    if (op === 'host')
      return (await remember(db, id, v('route'), v('outlet'), v('stage'), v('due'), v('note')))
        ? 'saved#hosts'
        : 'invalid';
    if (op === 'revise') {
      const next = await revise(db, id);
      return next ? 'created&open=' + next : 'invalid';
    }
    if (op === 'create') {
      const amount = integer(v('amount') || '0', 1e10),
        cap = integer(v('cap') || '5', 100),
        pct = integer(v('pct') || '0', 50);
      if (
        amount == null ||
        pct == null ||
        cap == null ||
        ((amount || pct) && (!cap || !amount || !v('confirm')))
      )
        return 'terms';
      const key = v('host')
        ? await prepare(db, v('host'), v('product'), v('issue') as Issue, Number(v('days')), {
            amount,
            cap,
            pct,
            occasion: v('occasion'),
          })
        : await createRoute(
            db,
            v('product'),
            v('issue') as Issue,
            v('route') as Route,
            v('outlet'),
            Number(v('days')),
            { amount, cap, pct, occasion: v('occasion') },
          );
      return key ? 'created&open=' + key : 'invalid';
    }
    if (!['posted', 'cost', 'pause'].includes(op)) return 'invalid';
    const creative = integer(v('creative') || '0', 1e12),
      credit = integer(v('credit') || '0', 1e12);
    if (creative == null || credit == null) return 'invalid';
    const spent = integer(v('spend'), 1e12),
      exposure = v('exposure') ? integer(v('exposure'), 1e8) : null;
    if (op === 'cost' && (spent == null || (v('exposure') && exposure == null))) return 'invalid';
    const q =
      op === 'cost'
        ? 'spend=$2,exposure=$3,creative_cost=$4,credit_cost=$5'
        : op === 'posted'
          ? 'linked_cost=linked_cost or posted_at is null,cost_plan=case when posted_at is null then (select id from public.acquisition_plans where closed is null and ends>=(now() at time zone app.business_tz())::date limit 1) else cost_plan end,posted_at=coalesce(posted_at,now())'
          : 'active=false';
    const r = await db.query(
      'update public.hub_pages set ' +
        q +
        ' where id=$1 and route is not null and ' +
        (op === 'cost' ? 'posted_at is not null' : 'active'),
      op === 'cost' ? [id, spent, exposure, creative, credit] : [id],
    );
    return r.rowCount ? 'saved&open=' + id : 'invalid';
  }).catch((e) => (e.message === 'margin' ? 'margin' : 'invalid'));
  for (const route of [
    path,
    '/',
    '/acquisition',
    '/acquisition/plan',
    '/growth',
    '/gifts',
    '/acquisition/hub',
    '/content/studio',
  ])
    revalidatePath(route);
  redirect(path + '?result=' + state);
}
