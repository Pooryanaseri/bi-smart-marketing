'use server';
import { marketEvidence } from '@/modules/competitors/response';
import { approvedIssues } from '@/modules/support/confirmation';
import { choices } from '@/modules/support/options';
import { randomUUID } from 'node:crypto';
import { redirect } from 'next/navigation';
import { revalidatePath } from 'next/cache';
import { getSessionClaims } from '@/lib/auth';
import { businessToday } from '@/lib/as-of';
import { withTenant } from '@/lib/db';
import { claimsFor } from '@/modules/support';
import { context, native, people, plans, targets, usable, type Kind } from '@/modules/support/reviews';
import {
  recommend,
  groups,
  goals,
  sales,
  modes,
  risks,
  validPlan,
  overlapsAction,
  type Plan,
} from '@/modules/support/audience';
type Binding = {
  store: string;
  actor: string;
  stamp: string;
  kind: Kind;
  id: string;
  version: number;
  desk?:boolean;
  draft?: Plan;
  terms?: string;
};
export async function change(x: Binding, f: FormData) {
  const c = await getSessionClaims('/decisions');
  if (
    !c ||
    c.sub !== x.actor ||
    !((c.seller_role === 'owner' && c.seller_id === x.store) || c.seller_role === 'support')
  )
    redirect('/');
  const url = '/decisions?store=' + x.store;
  const day = businessToday();
  let msg = 'saved';
  try {
    await withTenant(c.seller_role === 'support' ? claimsFor(c, x.store) : c, async (db) => {
      await db.query(
        "select pg_advisory_xact_lock(hashtextextended('reviews:'||app.current_seller_id()::text,0))",
      );
      const ctx = await context(db);
      if (!ctx || ctx.stamp !== x.stamp) throw Error('changed');
      const get = (k: string, n = 500) => {
        const s = String(f.get(k) ?? '').trim();
        if (s.length > n) throw Error('invalid');
        return s;
      };
      const amount = (k: string, empty = false) => {
        const n = get(k, 12).replace(/[۰-۹]/g, (d) => String('۰۱۲۳۴۵۶۷۸۹'.indexOf(d)));
        if (!/^\d+$/.test(n) && !(empty && !n)) throw Error('invalid');
        return n;
      };
      const op = get('op'),
        note = get('note');
      const put = async (body: unknown, state: string) => {
        let v = x.version;
        const id = x.id || randomUUID();
        if (!v) {
          await db.query('insert into public.coach_reviews(kind,id,body) values($1,$2,$3)', [
            x.kind,
            id,
            body,
          ]);
          v = 1;
          if (state === 'pending') return;
        }
        const updated = await db.query(
          'update public.coach_reviews set body=$1,state=$2 where seller_id=app.current_seller_id() and kind=$3 and id=$4 and version=$5',
          [body, state, x.kind, id, v],
        );
        if (!updated.rowCount) throw Error('changed');
      };
      if (x.kind === 'profile') {
        if (!Object.hasOwn(sales, get('model'))) throw Error('invalid');
        return put(
          {
            ...Object.fromEntries(
              Object.entries(choices(ctx.profile.industry, ['credit', 'mixed'].includes(get('model')))).map(
                ([k, opts]) => {
                  const picked = f.getAll('pick-' + k).map(String);
                  if (picked.some((t) => ![...opts, 'نمی‌دانم'].includes(t))) throw Error('invalid');
                  const value = [...new Set([...picked, get(k, 300)])].filter(Boolean).join('، ');
                  if (value.length > 500) throw Error('invalid');
                  return [k === 'channels' ? 'sources' : k, value];
                },
              ),
            ),
            model: get('model'),
            budget: amount('budget', true),
            noContact: f.has('noContact'),
            noDiscount: f.has('noDiscount'),
          },
          'pending',
        );
      }
      if (x.kind !== 'plan') {
        if (ctx.owner || !ctx.decide || !['ready', 'info', 'rejected'].includes(op)) throw Error('invalid');
        const row = (await native(db)).find((r) => r.kind === x.kind && r.id === x.id);
        if (!row || row.version !== x.version || row.raw !== x.terms) throw Error('changed');
        const t = row.terms;
        if (
          op === 'ready' &&
          ((ctx.profile.noContact &&
            (x.kind === 'campaigns' || ['sms', 'email'].includes(String(t.recommended_channel)))) ||
            (ctx.profile.noDiscount && [t.incentive_type, t.recommended_incentive].includes('discount')) ||
            (ctx.profile.budget !== '' &&
              Number(t.expected_cost ?? t.budget ?? 0) > Number(ctx.profile.budget)))
        )
          throw Error('invalid');
        if (op !== 'ready' && !note) throw Error('note');
        if (row.version && row.state !== 'info') {
          const q = await db.query(
            "update public.coach_reviews set state='pending',body=$1 where id=$2 and kind=$3 and version=$4 and seller_id=app.current_seller_id() returning version",
            [{ terms: row.terms, note }, x.id, x.kind, x.version],
          );
          x.version = q.rows[0].version;
        }
        return put('{"terms":' + row.raw + ',"note":' + JSON.stringify(note) + '}', op);
      }
      const allPlans = await plans(db);
      const r = allPlans.find((a) => a.id === x.id);
      if (x.id && (!r || r.version !== x.version)) throw Error('changed');
      const market=r?.body.market ?? x.draft?.market;
      if (market && ['submit','approve','consent'].includes(op)) {
        const current=await marketEvidence(db,market.id,day);
        if (current && (current.reviewReason || current.kind==='verify') &&
            (op==='consent'||get('risk')!=='observe')) throw Error('changed');
        if (!current || current.version!==market.version || (op==='approve' && ctx.owner))
          throw Error('changed');
      }
      if (op === 'cancelled' && r) return put(r.body, 'cancelled');
      if (op === 'done' && market && !r?.live) throw Error('changed');
      if (op === 'done' && r && ctx.owner && r.state === 'ready' && r.body.start <= day) {
        const outcome = get('outcome');
        if (!note || !['positive', 'negative', 'unknown'].includes(outcome)) throw Error('note');
        return put(
          {
            ...r.body,
            result: {
              note,
              cost: amount('actual'),
              profit: get('profit', 20),
              revenue: amount('revenue', true),
              success: get('success'),
              outcome,
            },
          },
          'done',
        );
      }
      if (
        op === 'consent' &&
        r &&
        ctx.owner &&
        r.state === 'consent' &&
        usable(r, ctx, day, await people(db, day))
      )
        return put(r.body, 'ready');
      if ((op === 'info' || op === 'rejected') && ctx.decide && r && ['pending', 'info'].includes(r.state)) {
        if (!note) throw Error('note');
        return put({ ...r.body, note }, op);
      }
      if (
        !['submit', 'approve'].includes(op) ||
        (op === 'approve' && (!r || !ctx.decide || !['pending', 'info'].includes(r.state)))
      )
        throw Error('invalid');
      const draft = r?.body ?? x.draft;
      if (!draft || !Object.hasOwn(groups, draft.group) || !Object.hasOwn(goals, draft.goal))
        throw Error('invalid');
      if (draft.market && get('issue')!==draft.issue) throw Error('changed');
      const issues = draft.finding ? await approvedIssues(db) : [];
      if (draft.finding) {
        const link = draft.finding;
        if (
          get('issue') !== draft.issue ||
          !issues.some((i) => i.id === link.id && i.revision === link.revision && i.title === draft.issue)
        )
          throw Error('changed');
      }
      const idea = recommend(ctx.profile, draft.group, draft.goal);
      const b: Plan = {
        ...draft,
        guidance: idea.guidance,
        reason: draft.market ? draft.reason : idea.reason,
        profile: ctx.stamp,
        note,
        action: get('action', 1000),
        issue: get('issue'),
        label: get('label'),
        message: get('message'),
        metric: get('metric'),
        person: get('person'),
        start: get('start'),
        end: get('end'),
        cost: get('costType') === 'paid' ? amount('cost') : '0',
        costUnknown: get('costType') === 'unknown',
        costKind: get('costType') === 'paid' ? get('costKind', 50) : '',
        mode: get('mode') as Plan['mode'],
        risk: get('risk') as Plan['risk'],
        cap: Number(amount('cap')),
        ids: [],
      };
      if (
        !['free', 'paid', 'unknown'].includes(get('costType')) ||
        (get('costType') === 'paid' && !Number(b.cost)) ||
        (op === 'approve' && (b.costUnknown || (b.risk === 'spend' && !Number(b.cost))))
      )
        throw Error('invalid');
      if (!Object.hasOwn(modes, b.mode) || !Object.hasOwn(risks, b.risk)) throw Error('invalid');
      if (b.mode !== 'period') b.end = b.start;
      if (b.mode === 'one') b.cap = 1;
      if (
        ![b.start, b.end].every(
          (d) =>
            /^\d{4}-\d\d-\d\d$/.test(d) &&
            Number.isFinite(Date.parse(d)) &&
            new Date(d).toISOString().slice(0, 10) === d,
        ) ||
        b.start < day ||
        !validPlan(b, ctx.profile)
      )
        throw Error('invalid');
      const pool = await people(db, day);
      b.ids = [...new Set(f.getAll('member').map(String))];
      if (b.mode === 'period') b.ids = [];
      if (!['prospect', 'custom'].includes(b.group)) {
        const live = targets(b, ctx.profile, pool);
        if (!live.length || (b.mode !== 'period' && live.length !== b.ids.length)) throw Error('members');
      } else b.ids = [];
      if (
        (b.finding || b.market) &&
        allPlans.some((a) => {
          if (a.id === x.id || !['pending', 'info', 'consent', 'ready'].includes(a.state)) return false;
          const prior = a.body.finding;
          if (prior && !issues.some((i) => i.id === prior.id && i.revision === prior.revision)) return false;
          return overlapsAction(a.body, b);
        })
      )
        throw Error('duplicate');
      if (op === 'approve' && draft.profile !== ctx.stamp) throw Error('changed');
      return put(
        b,
        op === 'submit'
          ? 'pending'
          : !ctx.owner && (b.risk !== 'observe' || +b.cost > 0)
            ? 'consent'
            : 'ready',
      );
    });
  } catch (e) {
    const reason = (e as Error).message;
    msg = ['invalid', 'changed', 'note', 'members', 'duplicate'].includes(reason) ? reason : 'failed';
  }
  for (const p of ['/', '/support', '/growth', '/decisions', '/report']) revalidatePath(p);
  if (x.desk && c.seller_role==='support' && msg==='saved') redirect('/support?review='+x.store+'&reviewed=yes#triage');
  redirect(url + '&msg=' + msg + (x.id ? '#r-' + x.id : ''));
}
