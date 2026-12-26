'use server';
import { getSessionClaims } from '@/lib/auth';
import { analyticsAsOf, businessToday } from '@/lib/as-of';
import { withTenant } from '@/lib/db';
import { integer } from '@/lib/acquisition-plan';
import { createRoute, type Route } from '@/modules/hub/routes';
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
    if (op === 'create') {
      const key = await createRoute(
        db,
        v('product'),
        v('issue') as Issue,
        v('route') as Route,
        v('outlet'),
        Number(v('days')),
      );
      return key ? 'created&open=' + key : 'invalid';
    }
    if (!['posted', 'cost', 'pause'].includes(op)) return 'invalid';
    const spent = integer(v('spend'), 1e12),
      exposure = v('exposure') ? integer(v('exposure'), 1e8) : null;
    if (op === 'cost' && (spent == null || (v('exposure') && exposure == null))) return 'invalid';
    const q =
      op === 'cost'
        ? 'spend=$2,exposure=$3'
        : op === 'posted'
          ? 'posted_at=coalesce(posted_at,now())'
          : 'active=false';
    const r = await db.query(
      'update public.hub_pages set ' +
        q +
        ' where id=$1 and route is not null and ' +
        (op === 'cost' ? 'posted_at is not null' : 'active'),
      op === 'cost' ? [id, spent, exposure] : [id],
    );
    return r.rowCount ? 'saved&open=' + id : 'invalid';
  }).catch(() => 'invalid');
  for (const route of [path, '/acquisition/hub', '/content/studio']) revalidatePath(route);
  redirect(path + '?result=' + state);
}
