import {marketEvidence} from '../competitors/response';
import {businessToday} from '../../lib/as-of';
import { approvedIssues } from './confirmation';
import type { PoolClient } from 'pg';
import { eligible, validPlan, type Person, type Plan, type Profile } from './audience';
export type Kind = 'profile' | 'plan' | 'campaigns' | 'smart_suggestions';
export type Row<T> = {
  id: string;
  kind: Kind;
  version: number;
  state: string;
  body: T;
  live: boolean;
  history: { role: string; state: string; note?: string; action?: string; at: string }[];
};
export type Native = {
  id: string;
  kind: 'campaigns' | 'smart_suggestions';
  title: string;
  description: string;
  raw: string;
  terms: Record<string, unknown>;
  version: number;
  state: string;
  note: string;
  live: boolean;
};
export async function installed(db: PoolClient) {
  return (await db.query("select to_regclass('public.coach_reviews') is not null ok")).rows[0].ok;
}
export async function context(db: PoolClient) {
  const r = (
    await db.query(`select app.review_authority() authority,
 exists(select from public.seller_members m where m.seller_id=s.id and m.role='support' and app.review_live(m.user_id,'support')) reviewer_ready,app.claimed_membership_role() who,
 app.shop_guide() and app.support_may_enter_data() and exists(select from public.seller_members m where m.user_id=app.current_user_id() and m.seller_id=s.id and not(m.support_blocks && array['finance','goal','reports','sales'])) can,
 coalesce(b.industry_key,s.industry,'other') industry,b.purchase_cycle cycle,b.sales_channels channels,r.body,r.version
 from public.sellers s left join public.business_profiles b on b.seller_id=s.id left join public.coach_reviews r on r.seller_id=s.id and r.kind='profile'
 where s.id=app.current_seller_id() and not(app.current_claims() ? 'monitor_visit')`)
  ).rows[0];
  if (!r || !(r.who === 'owner' || (r.who === 'support' && r.can))) return null;
  const profile: Profile = {
    model: 'normal',
    limits: '',
    area: '',
    market: '',
    stage: '',
    exclude: '',
    niche: '',
    budget: '',
    noContact: false,
    noDiscount: false,
    ...r.body,
    industry: r.industry,
    cycle: r.cycle ?? '',
    channels: (r.channels ?? []).join(','),
  };
  const stamp = JSON.stringify([r.version ?? 0, r.industry, r.channels, r.cycle]);
  return {
    profile,
    hasCoach: Boolean(r.reviewer_ready),
    stamp,
    authority: r.authority as string,
    owner: r.who === 'owner',
    decide: r.who === r.authority,
    version: Number(r.version ?? 0),
  };
}
export async function people(db: PoolClient, day: string, term="") {
  return (
    await db.query<Person>(
      `with debt as (select customer_id,bool_or(status='bounced' or (status='open' and due_date<$1::date)) late,bool_and(status='cleared') settled,bool_or(status<>'cleared') unpaid from public.acc_cheques where direction='received' and seller_id=app.current_seller_id() group by 1),
 requests as (select distinct customer_id from public.inquiries where seller_id=app.current_seller_id() and status='open' and outcome<>'bought'),
 buyers as(select customer_id,segment,frequency from public.customer_rfm_fast($1::date))
 select c.id,c.code,b.segment,coalesce(b.frequency>1,false) repeat,q.customer_id is not null inquiry,
 coalesce(d.late,false) late,coalesce(d.settled,false) settled,coalesce(d.unpaid,false) or c.cash_only "creditBlocked",
 c.marketing_consent and not c.archived_for_marketing and c.consent_sms and c.phone_norm is not null and c.sms_undeliverable_at is null contact
 from public.customers c left join buyers b on b.customer_id=c.id left join requests q on q.customer_id=c.id left join debt d on d.customer_id=c.id
 where c.seller_id=app.current_seller_id() and c.erased_at is null and ($2='' or strpos(c.code,$2)>0) order by c.code,c.id`,
      [day,term],
    )
  ).rows;
}
export async function plans(db: PoolClient, known?: Awaited<ReturnType<typeof approvedIssues>>) {
  const list = (
    await db.query<Row<Plan>>(
      `select id,kind,body,state,version,history,app.review_live(reviewer,authority) live from public.coach_reviews where kind='plan' and seller_id=app.current_seller_id() order by modified desc`,
    )
  ).rows;
  if (list.some((r) => r.body.finding)) {
    const issues = known ?? await approvedIssues(db);
    for (const r of list) {
      const link = r.body.finding;
      if (link && !issues.some((i) => i.id === link.id && i.revision === link.revision)) r.live = false;
    }
  }
  const checked=new Map<string,string|undefined>();
  const day=businessToday();
  for (const r of list) {
    const market=r.body.market;
    if (!market || !['ready','consent','pending'].includes(r.state)) continue;
    if (!checked.has(market.id)) checked.set(market.id,(await marketEvidence(db,market.id,day))?.version);
    if ((market.reviewOnly && r.body.risk!=='observe') || !checked.get(market.id) || checked.get(market.id)!==market.version) r.live=false;
  }
  return list;
}
export function targets(b: Plan, p: Profile, pool: Person[]) {
  const members = eligible(pool, b.group, b.risk, ['mixed', 'credit'].includes(p.model));
  return b.mode === 'period'
    ? members.slice(0, b.cap)
    : members.filter((m) => b.ids.includes(m.id)).slice(0, b.cap);
}
export function usable(
  r: Row<Plan>,
  ctx: NonNullable<Awaited<ReturnType<typeof context>>>,
  day: string,
  pool: Person[],
) {
  const b = r.body;
  return (
    r.live &&
    b.profile === ctx.stamp &&
    b.end >= day &&
    validPlan(b, ctx.profile) &&
    (['custom', 'prospect'].includes(b.group) || targets(b, ctx.profile, pool).length > 0)
  );
}
export async function duePlans(db: PoolClient, day: string, known?: Awaited<ReturnType<typeof approvedIssues>>) {
  if (!(await installed(db))) return [];
  const list = (await plans(db,known)).filter(
    (r) => r.state === 'ready' && r.body.start <= day && r.body.end >= day,
  );
  if (!list.length) return [];
  const ctx = await context(db);
  if (!ctx) return [];
  const pool = await people(db, day);
  return list
    .filter((r) => usable(r, ctx, day, pool))
    .sort((a,b)=>a.body.end.localeCompare(b.body.end))
    .map((r) => ({ id: r.id, action: r.body.action, person: r.body.person }));
}
export async function native(db: PoolClient) {
  return (
    await db.query<Native>(`with queue as (
 select 'campaigns' kind,id,name title,message description,app.review_terms(to_jsonb(c)) terms from public.campaigns c where seller_id=app.current_seller_id() and status in ('pending_approval','approved')
 union all select 'smart_suggestions',id,title,description,app.review_terms(to_jsonb(s)) from public.smart_suggestions s where seller_id=app.current_seller_id() and status in ('pending_approval','approved','scheduled') and expires_at>now() and suggestion_type<>'no_action')
 select q.*,q.terms::text raw,coalesce(r.version,0) version,case when r.body->'terms'=q.terms then r.state else 'pending' end state,r.body->>'note' note,coalesce(app.review_live(r.reviewer,r.authority),false) live
 from queue q left join public.coach_reviews r on r.kind=q.kind and r.id=q.id and r.seller_id=app.current_seller_id() order by kind,id`)
  ).rows;
}

/** Only matching, current decisions unlock the owner's final approval. SQL checks again when writing. */
export async function ownerApprovals(db: PoolClient) {
  const direct = (await db.query("SELECT app.review_authority()='owner' AS ok")).rows[0].ok === true;
  const ready = direct ? [] : (await native(db)).filter((n) => n.live && n.state === 'ready');
  return {
    direct,
    campaigns: ready.filter((n) => n.kind === 'campaigns').map((n) => n.id),
    suggestions: ready.filter((n) => n.kind === 'smart_suggestions').map((n) => n.id),
  };
}
