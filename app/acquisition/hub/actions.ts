'use server';
import { getSessionClaims } from '@/lib/auth';
import { withTenant } from '@/lib/db';
import { businessToday, analyticsAsOf } from '@/lib/as-of';
import { money } from '@/modules/hub/guide';
import { redirect } from 'next/navigation';
import { revalidatePath } from 'next/cache';
const path = '/acquisition/hub';
export async function change(f: FormData) {
  const c = await getSessionClaims(path);
  if (c?.seller_role !== 'owner') redirect('/');
  const v = (k: string) => String(f.get(k) ?? '').trim(),
    op = v('op'),
    id = v('id');
  const state = await withTenant(c, async (db) => {
    const run = async (sql: string, args: unknown[] = []) => {
      const r = await db.query(sql, args);
      if (!r.rowCount) throw Error();
      return r.rows[0];
    };
    if (['model', 'stage', 'single'].includes(op) && analyticsAsOf() !== businessToday()) throw Error();
    if (op === 'model') {
      await run(
        'insert into public.hub_rules(growth_mode) values($1) on conflict(seller_id) do update set growth_mode=excluded.growth_mode,allow_single=false,single_author=null,author=app.current_user_id()',
        [v('mode') || null],
      );
    } else if (op === 'single') {
      const enable = v('single') === 'yes';
      if (enable && v('agree') !== 'on') throw Error();
      await run(
        `update public.hub_rules set allow_single=$1,single_author=case when $1 then app.current_user_id() end,author=app.current_user_id(),quota=0
       where not $1 or (growth_mode in ('once','rare','project') and exists(select from public.referral_programs p where p.enabled and p.min_referrer_orders=2 and p.seller_id=app.current_seller_id()))`,
        [enable],
      );
    } else if (op === 'contact') {
      await run(
        'insert into public.hub_rules(contact_cost) values($1) on conflict(seller_id) do update set contact_cost=excluded.contact_cost,author=app.current_user_id()',
        [money(v('cost'))],
      );
    } else if (op === 'rewards') {
      const a = money(v('gift')),
        b = money(v('reward'));
      if (!a || !b || v('agree') !== 'on') throw Error();
      await run(
        `insert into public.referral_programs(seller_id,enabled,referee_reward,referrer_reward)
select app.current_seller_id(),true,$1::numeric,$2::numeric where (app.gift_gate(app.current_seller_id(),$1::numeric+$2::numeric)->>'ok')::boolean
on conflict(seller_id) do update set enabled=true,referee_reward=excluded.referee_reward,referrer_reward=excluded.referrer_reward where referral_programs.referrer_reward_type='wallet'`,
        [a, b],
      );
      await db.query('update public.hub_rules set quota=0,author=app.current_user_id()');
    } else if (op === 'quota') {
      const n = money(v('quota'));
      if (n === null || n > 20 || (n > 0 && (v('agree') !== 'on' || analyticsAsOf() !== businessToday())))
        throw Error();
      if (n > 0) {
        const row = await run(
          `select referee_reward+referrer_reward cost from public.referral_programs where enabled and referrer_reward_type='wallet' and referee_reward>0 and (app.gift_gate(seller_id,referee_reward+referrer_reward)->>'ok')::boolean`,
        );
        if (Number(row.cost) !== Number(v('cost'))) throw Error();
      }
      await run(
        'insert into public.hub_rules(author,quota) values(app.current_user_id(),$1) on conflict(seller_id) do update set quota=excluded.quota,author=excluded.author',
        [n],
      );
    } else if (op === 'coach') {
      if (id)
        await run(
          "select 1 from public.seller_members where user_id=$1 and role='staff' and status='active' and not pos_only",
          [id],
        );
      await run(
        'insert into public.hub_rules(author,coach) values(app.current_user_id(),$1) on conflict(seller_id) do update set coach=excluded.coach,author=excluded.author',
        [id || null],
      );
    } else if (op === 'invite') {
      if (analyticsAsOf() !== businessToday()) throw Error();
      const row = await run('select public.hub_referrals(true) n');
      return 'invited' + row.n;
    } else if (op === 'page') {
      await run(
        `insert into public.hub_pages(title,detail,category,channel,theme,tool,window_days,alternate)
select $1,$2,$3,$4,$5,$6,$7::smallint,nullif($8,'') where exists(select from public.storefront_settings where enabled)
and exists(select from public.products p left join public.product_categories pc on pc.id=p.category_id where p.is_active and p.sale_price>0 and ($3='' or pc.name=$3))`,
        ['title', 'detail', 'category', 'channel', 'theme', 'tool', 'window_days', 'alternate'].map(v),
      );
    } else if (op === 'toggle') {
      await run('update public.hub_pages set active=$2 where id=$1', [id, v('on') === 'yes']);
    } else if (op === 'stage') {
      const amount = (k: string) => {
        if (!v(k)) return null;
        const a = money(v(k));
        if (!a) throw Error();
        return a;
      };
      if (v('occasion') && v('voluntary') !== 'yes') throw Error();
      const due = v('stage') === 'lost' ? null : v('due') || businessToday();
      await run(
        `insert into public.hub_contacts(inquiry_id,stage,due,barrier,budget,deal,decision_on,proposal,occasion_kind)
select q.id,$2,$3::date,$4,$5,$6,$7::date,$8,$9 from public.v_acquisition_followup q where q.id=$1 and q.status='open' and q.customer_id is not null
and ($7::date is null or $7::date between (q.created_at at time zone app.business_tz())::date and (q.created_at at time zone app.business_tz())::date+385)
and ($3::date is null or $3::date <= (q.created_at at time zone app.business_tz())::date+385)
and not exists(select from public.v_valid_invoices i where i.customer_id=q.customer_id and i.status='completed')
on conflict(seller_id,inquiry_id) do update set budget=excluded.budget,deal=excluded.deal,decision_on=excluded.decision_on,proposal=excluded.proposal,occasion_kind=excluded.occasion_kind,barrier=excluded.barrier,stage=excluded.stage,due=excluded.due,changed=now()`,
        [
          id,
          v('stage'),
          due,
          v('barrier') || null,
          amount('budget'),
          amount('deal'),
          v('decision') || null,
          v('proposal') || null,
          v('occasion') || null,
        ],
      );
      if (v('done') === 'on')
        await run('select public.update_inquiry($1,$2,true)', [id, v('outcome') || null]);
    } else if (op === 'settlement') {
      await run(
        'update public.hub_deals set settlement=$2 where id=$1 and seller_id=app.current_seller_id() and link is not null',
        [id, v('settlement')],
      );
    } else if (op === 'directory') {
      await run(
        `insert into public.hub_directory(label,city,trade,wanted,visible,audience,capacity,lat,lng) select name,$1,$2,$3,$4,$5,$6,$7,$8 from public.sellers where id=app.current_seller_id()
on conflict(seller_id) do update set city=excluded.city,trade=excluded.trade,wanted=excluded.wanted,visible=excluded.visible,audience=excluded.audience,capacity=excluded.capacity,lat=excluded.lat,lng=excluded.lng,label=excluded.label`,
        [
          v('city'),
          v('trade'),
          v('wanted'),
          v('visible') === 'on',
          v('audience'),
          v('capacity') || null,
          v('lat') || null,
          v('lng') || null,
        ],
      );
    } else if (op === 'propose') {
      const limit = money(v('limit'));
      if (!limit || limit > 100 || v('placement').length < 3) throw Error();
      await run(
        `insert into public.hub_deals(partner,pct,amount,gift_limit,placement)
       select $1,$2,$3,$4,$5 where not exists(select from public.hub_deals where seller_id=app.current_seller_id() and partner=$1 and settlement='late')
       and not exists(select from public.hub_directory where seller_id in (app.current_seller_id(),$1) and capacity<$4)`,
        [id, money(v('pct')), money(v('amount')), limit, v('placement')],
      );
    } else if (op === 'accept' || op === 'close') {
      return (await run('select public.hub_decide($1,$2) result', [id, op === 'accept'])).result;
    } else throw Error();
    return 'saved';
  }).catch(() => 'error');
  revalidatePath('/');
  revalidatePath('/customers');
  revalidatePath('/settings');
  revalidatePath(path);
  revalidatePath('/acquisition/plan');
  revalidatePath('/inquiries');
  revalidatePath('/growth');
  redirect(path + '?result=' + state);
}
