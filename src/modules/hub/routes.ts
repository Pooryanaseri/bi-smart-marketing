import type { PoolClient } from 'pg';
import { eligibleTouches } from './attribution.ts';
import { draft, strategies, type Issue } from '../studio/brief.ts';
import type { Product } from '../studio/copy.ts';
export const outlets = {
  local: [
    'محل رفت‌وآمد مشتری',
    'offline',
    'با اجازه مسئول محل، کارت راهنمای انتخاب را کنار محل انتظار بگذار. این رمزینه را جای دیگری استفاده نکن.',
  ],
  partner: [
    'همکار مکمل',
    'offline',
    'از یک کسب‌وکار مکمل اجازه بگیر راهنما را به مراجعان علاقه‌مند نشان دهد. برای همکار بیرون شبکه، سهم را فقط پس از توافق ثبت کن.',
  ],
  community: [
    'گروه محلی تلگرام',
    'telegram',
    'با اجازه مدیر گروه، راهنمای کاربردی را یک بار در گروه مرتبط منتشر کن. پیام خصوصی ناخواسته نفرست.',
  ],
  social: [
    'صفحه همکار در اینستاگرام',
    'instagram',
    'با یک صفحه مکمل برای یک استوری آموزشی مشترک هماهنگ کن. پیوند را روی همان استوری قرار بده.',
  ],
  search: [
    'جستجوی محلی',
    'organic_search',
    'در صفحه معرفی کسب‌وکار در فهرست محلی، نام کالا و شهر را همراه پیوند راهنما قرار بده.',
  ],
} as const;
export type Route = keyof typeof outlets;
export function locations(product: string) {
  if (/کتاب|لوازم تحریر|دفترچه/.test(product))
    return ['آموزشگاه یا کتابخانه', 'راهنمای انتخاب متناسب با سطح و بودجه'];
  if (/اسباب بازی|سیسمونی|کودک/.test(product))
    return ['آتلیه کودک یا فروشگاه سیسمونی', 'انتخاب هدیه بر پایه سن و بودجه'];
  if (/مبل|فرش|پرده|دکور/.test(product)) return ['طراح داخلی یا فروشگاه پرده', 'مقایسه ابعاد و هماهنگی رنگ'];
  if (/موبایل|گوشی|لپ‌تاپ/.test(product)) return ['مرکز تعمیرات یا لوازم جانبی', 'سازگاری و هزینه نهایی'];
  if (/ورزش|بدنسازی|دوچرخه/.test(product)) return ['باشگاه ورزشی', 'انتخاب بر اساس نوع تمرین'];
  if (/طلا|النگو|گردنبند|انگشتر|جواهر|پلاک|دستبند/.test(product))
    return ['مزون یا آتلیه عروسی', 'انتخاب هدیه متناسب با بودجه و مقایسه اجرت'];
  if (/کفش|کیف|مانتو|لباس|پوشاک/.test(product))
    return ['خیاطی یا فروشگاه مکمل پوشاک', 'راهنمای اندازه و هماهنگ کردن رنگ'];
  if (/قهوه|کیک|شیرینی|غذا/.test(product))
    return ['محل کار یا فضای رویداد', 'انتخاب پذیرایی متناسب با تعداد مهمان'];
  if (/آرایش|زیبایی|پوست/.test(product)) return ['سالن زیبایی یا مزون', 'مقایسه کاربرد و قیمت گزینه‌ها'];
  return ['کسب‌وکار مکمل در محله', 'مقایسه دو گزینه متناسب با بودجه'];
}
export type Offer = { amount: number; cap: number; pct: number; occasion: string };
export type Trial = {
  repeats?: number;
  mature90?: number;
  repeatProfit?: number | null;
  prior_route?: string | null;
  window_days?: number;
  submitted?: number;
  creative?: number;
  credit?: number;
  paid?: number;
  used?: number;
  remaining?: number;
  expired?: number;
  returnCost?: number;
  returns?: number;
  unverified?: boolean;
  incentive?: string | null;
  max_rewards?: number;
  reward?: number;
  pct?: number;
  issued?: number;
  commission?: number;
  occasion?: string;
  cost_plan?: string | null;
  linked_cost?: boolean;
  id: string;
  route: Route;
  outlet: string;
  title: string;
  active: boolean;
  posted_at: string | null;
  spend: number | null;
  exposure: number | null;
  views: number;
  forms: number;
  requests: number;
  buyers: number;
  gain: number | null;
  sales: number;
  days: number;
  pending: number;
  focus_product: string;
  stock: boolean;
  brief: Issue;
  newcomers: number;
};
export function economics(t: Trial) {
  const cost = t.spend == null ? null : t.spend + (t.creative ?? 0) + (t.credit ?? 0) + (t.returnCost ?? 0);
  const share = Math.max(t.commission ?? 0, t.paid ?? 0);
  // Completed invoice profit already reflects wallet deductions. Outstanding credits are exposure only.
  const net = t.gain == null || cost == null || t.unverified ? null : t.gain - cost - share;
  const reserved = t.remaining ?? (t.issued ?? 0) * (t.reward ?? 0);
  return { cost, share, net, reserved, safe: net == null ? null : net - reserved };
}
export function assess(t: Trial) {
  const e = economics(t),
    wait = t.window_days ?? 7;
  const result = (status: string, message: string, issue: Issue | null = null) => ({
    status,
    message,
    issue,
  });
  if (!t.active)
    return result('closed', 'مسیر متوقف شده است. خریدهای مربوط به درخواست‌های قبلی همچنان بررسی می‌شوند.');
  if (!t.stock)
    return result('stock', 'کالای اصلی در دسترس نیست. انتشار را متوقف کن و گزینه موجود انتخاب کن.');
  if (!t.posted_at)
    return result('ready', 'پیوند اختصاصی را یک بار در محل تعیین‌شده منتشر کن و ثبت انتشار را بزن.');
  if (t.gain == null || t.unverified)
    return result(
      'unknown',
      'بهای کالا یا اطلاعات مالی هدیه و تسویه کامل نیست. پیش از هزینه بیشتر آن را بررسی کن.',
    );
  if (t.spend == null) return result('cost', 'هزینه واقعی را ثبت کن. اگر رایگان بوده صفر وارد کن.');
  if (t.pending)
    return result(
      'pending',
      'هنوز ' +
        t.pending.toLocaleString('fa-IR') +
        ' متقاضی در مهلت خریدند. پیگیری کن و تا روشن شدن نتیجه هزینه را بیشتر نکن.',
    );
  if (t.exposure && t.exposure >= 30 && !t.views)
    return result('link', 'لینک و محل نمایش را با یک گوشی دیگر بررسی کن.');
  if (t.days < wait)
    return result(
      'early',
      'برای ارزیابی ' +
        (wait - t.days).toLocaleString('fa-IR') +
        ' روز دیگر زمان بده. فعلاً بودجه را بیشتر نکن.',
    );
  const stop = e.safe != null && e.safe < 0 ? 'هزینه تازه را متوقف کن. ' : '';
  if (t.forms >= 15 && (t.submitted ?? t.requests) < t.forms / 2)
    return result('fix', stop + 'مسیر تماس و توضیح فرم را اصلاح کن. عنوان را فعلاً ثابت نگه دار.', 'friction');
  if (t.views >= 30 && t.forms < 0.2 * t.views)
    return result('fix', stop + 'عنوان یا پیشنهاد را عوض کن. محل انتشار را ثابت نگه دار.', 'attention');
  if (!t.requests) return result('move', stop + 'درخواست نرسیده است. محل دیگری را با پیوند تازه امتحان کن.');
  if (!t.buyers)
    return result(
      'fix',
      stop + 'علت نخریدن را بپرس و فقط یک تغییر در پیشنهاد امتحان کن.',
      t.brief === 'trust' ? 'compare' : 'trust',
    );
  if (stop) return result('loss', stop + 'هزینه، تعهدهای باز و سهم همکار را مرور کن.');
  if (t.newcomers === 0)
    return result('move', 'خریداران قبلاً پرونده داشتند. برای رسیدن به افراد تازه، محل معرفی را تغییر بده.');
  return t.buyers >= 5 && Number(e.safe) > 0
    ? result('repeat', 'فقط یک آزمون هم‌اندازه در محل دوم تکرار کن. افزایش بودجه هنوز توجیه نشده است.')
    : result('wait', 'شواهد محدود است. آزمایش را بدون افزایش هزینه ادامه بده.');
}
export function retry(t: Trial) {
  return assess(t).issue;
}
export function verdict(t: Trial) {
  return assess(t).message;
}
export function value90(t: Trial) {
  const net = economics(t).safe;
  return t.buyers > 0 && t.buyers === t.mature90 && !t.pending && t.repeatProfit != null && net != null
    ? net + t.repeatProfit
    : null;
}
export function failed(t: Trial) {
  return (
    !!t.posted_at &&
    t.days >= (t.window_days ?? 14) &&
    !t.pending &&
    ((economics(t).safe ?? 0) < 0 || (!t.newcomers && t.views >= 30))
  );
}
export function recommend(history: Trial[], hasPartner: boolean, preferred?: Route) {
  const routes: Route[] = hasPartner
    ? ['partner', 'local', 'community', 'social', 'search']
    : ['local', 'community', 'search', 'social', 'partner'];
  const results = routes.map((route) => {
    const rows = history.filter((x) => x.route === route && x.posted_at);
    const mature = rows.filter(
      (t) => t.days >= (t.window_days ?? 7) && !t.pending && economics(t).safe != null && t.stock,
    );
    const net = mature.reduce((sum, t) => sum + Number(economics(t).safe), 0);
    const fresh = mature.reduce((sum, t) => sum + t.newcomers, 0);
    const value = mature.filter((t) => value90(t) != null);
    const long = value.reduce((s, t) => s + Number(value90(t)), 0);
    const people = value.reduce((s, t) => s + t.buyers, 0);
    const failures = rows
      .filter((t) => t.days <= 180 && t.days >= (t.window_days ?? 14) && !t.pending)
      .slice(0, 2);
    const blocked = failures.length === 2 && failures.every(failed);
    const avoid =
      blocked ||
      (rows.length && ['loss', 'move', 'stock', 'fix', 'unknown', 'link'].includes(assess(rows[0]).status));
    const weight = avoid ? -2 : net > 0 && fresh >= 5 ? 2 : rows.length ? 0 : 1;
    return { route, weight, net, fresh, blocked, perBuyer: people >= 5 ? long / people : null };
  });
  return results.sort(
    (a, b) =>
      b.weight - a.weight ||
      (a.weight === 2 && b.perBuyer != null && a.perBuyer != null ? b.perBuyer - a.perBuyer : 0) ||
      b.fresh - a.fresh ||
      Number(b.route === preferred) - Number(a.route === preferred),
  )[0];
}
export async function items(db: PoolClient) {
  return (
    await db.query<
      Product & { margin: number; companion: string | null; joint: number | null }
    >(`with visible as (select id,name,sale_price,category_id,decision_cost from public.products where is_active and sale_price>0 order by name,id limit 300),
 basket as materialized (select distinct it.invoice_id,it.product_id from public.v_valid_invoices v join public.invoice_items it on it.invoice_id=v.id join visible p on p.id=it.product_id
 where v.status='completed' and v.purchased_at between now()-interval '90 days' and now()),
 pairs as (select distinct on(a.product_id) a.product_id,b.product_id companion,count(*)::int joint from basket a join basket b on b.invoice_id=a.invoice_id and b.product_id<>a.product_id
 group by a.product_id,b.product_id having count(*)>=3 order by a.product_id,count(*) desc,b.product_id)
 select p.id,p.name,pairs.companion,pairs.joint,(p.sale_price-p.decision_cost)::float8 margin,p.sale_price::float8 price,coalesce(pc.name,'') category,sum(i.quantity)::float8 stock,0 sold
 from visible p left join pairs on pairs.product_id=p.id join public.inventory_events i on i.product_id=p.id left join public.product_categories pc on pc.id=p.category_id
 where p.decision_cost>0 and p.sale_price>p.decision_cost group by p.id,p.name,pairs.companion,pairs.joint,p.sale_price,p.decision_cost,pc.name having sum(i.quantity)>0 order by p.name,p.id`)
  ).rows;
}
export async function createRoute(
  db: PoolClient,
  product: string,
  issue: Issue,
  route: Route,
  outlet: string,
  windowDays: number,
  offer?: Offer,
  previous?: string,
) {
  if (
    !Object.hasOwn(strategies, issue) ||
    !Object.hasOwn(outlets, route) ||
    ![7, 14, 30].includes(windowDays) ||
    outlet.trim().length < 2 ||
    outlet.length > 80
  )
    return null;
  const choices = await items(db),
    p = choices.find((x) => x.id === product);
  if (!p) return null;
  const brief = draft(issue, p, choices, 'instagram', '');
  if (!brief) return null;
  if (previous) {
    const prior = (
      await db.query('select title,alternate,detail from public.hub_pages where id=$1', [previous])
    ).rows[0];
    if (!prior) return null;
    if (issue === 'friction') {
      brief.title = prior.title;
      brief.alternate = prior.alternate;
      if (prior.detail.includes(brief.body))
        brief.body = 'شماره‌ت برای پاسخ به همین درخواسته. دریافت پیام تبلیغاتی رو خودت انتخاب می‌کنی.';
    } else if (issue === 'attention' && prior.title === brief.title) {
      [brief.title, brief.alternate] = [brief.alternate, brief.title];
    }
  }
  const occasion = offer?.occasion.trim() || '';
  if (occasion.length > 45) return null;
  let gift = null;
  if (offer && (offer.amount || offer.pct)) {
    const { amount, pct, cap } = offer;
    if (
      ![amount, pct, cap].every(Number.isSafeInteger) ||
      amount < 1 ||
      amount > 1e10 ||
      pct < 0 ||
      pct > 50 ||
      cap < 1 ||
      cap > 100
    )
      return null;
    const margin = Number(
      (
        await db.query('select (sale_price-decision_cost)::float8 margin from public.products where id=$1', [
          product,
        ])
      ).rows[0]?.margin,
    );
    if (!(amount < margin * (1 - pct / 100))) throw Error('margin');
    const r = (
      pct
        ? await db.query('select public.create_partner_link($1,null,$2,$3,$4,30) r', [
            outlet.trim(),
            pct,
            amount,
            windowDays,
          ])
        : await db.query('select public.create_story_link($1,$2,$3,$4) r', [
            outlet.trim(),
            amount,
            windowDays,
            route === 'community' ? 'telegram' : route === 'social' ? 'instagram' : 'other',
          ])
    ).rows[0].r;
    if (!r.created || !r.id || amount >= Number(r.gate.avg_profit) * (1 - pct / 100)) throw Error('margin');
    gift = r.id;
  }
  const detail = issue === 'compare' ? 'دو گزینه رو کنار هم بذار و قیمت امروز رو ببین.' : brief.body;
  const tool =
    strategies[issue][3] === 'compare' &&
    choices.filter((x) => !p.category || x.category === p.category).length < 2
      ? 'budget'
      : strategies[issue][3];
  const id =
    (
      await db.query(
        `insert into public.hub_pages(title,alternate,detail,category,channel,theme,tool,window_days,route,outlet,brief,focus_product,incentive,max_rewards,occasion,prior_route)
 select $1,$2,$3,$4,$5,'jade',$6,$7,$8,$9,$10,$11,$12,$13,$14,$15 where exists(select from public.storefront_settings where enabled)
 on conflict do nothing returning id`,
        [
          brief.title,
          brief.alternate,
          ((occasion ? 'برای ' + occasion + ' · ' : '') + detail).slice(0, 300),
          p.category,
          outlets[route][1],
          tool,
          windowDays,
          route,
          outlet.trim(),
          issue,
          p.id,
          gift,
          gift ? offer?.cap : null,
          occasion || null,
          previous ?? null,
        ],
      )
    ).rows[0]?.id ?? null;
  if (!id && gift) throw Error('duplicate');
  return id;
}
export async function results(db: PoolClient) {
  const trials = (
    await db.query<Trial>(
      eligibleTouches +
        `,
 follow as (select e.page,s.customer_id,s.purchased_at<=now()-interval '90 days' mature,
 count(v.id)>0 repeated,case when count(v.id)=0 then 0 when bool_and(v.net_profit is not null and exists(select from public.invoice_items it where it.invoice_id=v.id)
 and not exists(select from public.invoice_items it where it.invoice_id=v.id and coalesce(it.cost_price,0)<=0)) then sum(v.net_profit) end extra
 from eligible e join sale s using(customer_id) left join public.v_valid_invoices v on v.customer_id=s.customer_id and v.status='completed'
 and (v.purchased_at,v.id)>(s.purchased_at,s.invoice) and v.purchased_at<s.purchased_at+interval '90 days' and v.purchased_at<=now()
 where e.last_rank=1 and e.page is not null group by e.page,s.customer_id,s.purchased_at),
 retention as (select page,count(*) filter(where mature)::int mature90,count(*) filter(where mature and repeated)::int repeats,
 case when bool_and(extra is not null) then sum(extra)::float8 end extra from follow group by page),
 earned as (select e.page,count(*)::int buyers,count(*) filter(where c.created_at>=h.created_at and c.created_at<=e.stamp)::int newcomers,
 sum(s.amount)::float8 sales,
 case when bool_and(s.net_profit is not null and exists(select from public.invoice_items it where it.invoice_id=s.invoice)
 and not exists(select from public.invoice_items it where it.invoice_id=s.invoice and coalesce(it.cost_price,0)<=0)) then sum(s.net_profit)::float8 end gain
 from eligible e join sale s using(customer_id) join public.customers c on c.id=e.customer_id join public.hub_pages h on h.id=e.page
 where e.last_rank=1 and h.route is not null group by e.page),
 asks as (select t.page,count(distinct t.customer_id)::int requests,
 count(distinct t.customer_id) filter(where s.purchased_at is null and t.stamp+make_interval(days=>t.days)>now())::int pending
 from touches t left join sale s using(customer_id) where t.page is not null and (s.purchased_at is null or s.purchased_at>=t.stamp) group by t.page),
 visits as (select page,count(inquiry_id)::int submitted,count(*)::int views,count(*) filter(where opened)::int forms from public.hub_visits group by page)
 select r.mature90,r.repeats,r.extra "repeatProfit",h.prior_route,h.window_days,h.creative_cost::float8 creative,h.credit_cost::float8 credit,coalesce(v.submitted,0) submitted,h.incentive,h.max_rewards,h.occasion,h.cost_plan,h.linked_cost,l.gift_amount::float8 reward,l.commission_pct::float8 pct,
 (select count(*)::int from public.gift_claims g where g.link_id=h.incentive and g.status='gifted') issued,
 h.id,h.route,h.outlet,h.brief,h.active,h.posted_at::text,h.focus_product,h.title,h.spend::float8,h.exposure,
 floor(extract(epoch from now()-h.posted_at)/86400)::int days,coalesce(e.sales,0) sales,coalesce(e.newcomers,0) newcomers,
 case when e.buyers is null then 0 else e.gain end gain,coalesce(e.buyers,0) buyers,
 coalesce(a.requests,0) requests,coalesce(a.pending,0) pending,coalesce(v.views,0) views,coalesce(v.forms,0) forms,
 exists(select from public.products p where p.id=h.focus_product and p.is_active and p.sale_price>p.decision_cost and p.decision_cost>0 and (select sum(quantity) from public.inventory_events i where i.product_id=p.id)>0) stock
 from public.hub_pages h left join public.gift_links l on l.id=h.incentive left join retention r on r.page=h.id left join earned e on e.page=h.id left join asks a on a.page=h.id left join visits v on v.page=h.id
 where h.route is not null order by h.created_at desc,h.id`,
    )
  ).rows;

  await reconcile(db, trials);
  if (!trials.some((t) => t.pct)) return trials;
  const payments = (await db.query('select public.partner_report() payments')).rows[0].payments as {
    id: string;
    commission: number;
    paid: number;
  }[];
  return trials.map((t) => ({
    ...t,
    paid: payments.find((x) => x.id === t.incentive)?.paid ?? 0,
    commission: payments.find((x) => x.id === t.incentive)?.commission ?? 0,
  }));
}
async function reconcile(db: PoolClient, trials: Trial[]) {
  if (!trials.length) return;
  const ledger = await db.query(`with lots as (
 select h.id page,g.id,lot.id lot,lot.amount,lot.remaining_amount,lot.expires_at,
 coalesce((select sum(case when t.transaction_type='debit' then a.amount when t.transaction_type='reversal' and t.direction=1 then -a.amount else 0 end)
 from public.wallet_allocations a join public.wallet_transactions t on t.id=a.transaction_id
 where a.credit_transaction_id=lot.id),0) used
 from public.hub_pages h join public.gift_claims g on g.link_id=h.incentive and g.status='gifted'
 left join public.wallet_transactions lot on lot.source_entity_id=g.id and lot.source_entity_type='system' and lot.transaction_type='credit'
 ), totals as (select page,bool_or(lot is null or used<0 or used>amount) unverified,
 sum(used)::float8 used, sum(case when expires_at>now() then remaining_amount else 0 end)::float8 remaining,
 sum(case when expires_at<=now() then greatest(0,amount-used) else 0 end)::float8 expired from lots group by page),
 touch as (
 select r.hub_page page,q.customer_id,q.created_at stamp from public.storefront_requests r join public.inquiries q on q.id=r.inquiry_id where r.hub_page is not null
 union all select h.id,g.customer_id,g.created_at from public.hub_pages h join public.gift_claims g on g.link_id=h.incentive and g.status='gifted'
 ), back as (
 select distinct on(i.id) t.page,i.id,i.total_amount,i.payment_method from public.v_valid_invoices i join touch t on i.customer_id=t.customer_id
 join public.hub_pages h on h.id=t.page where i.status='returned' and i.purchased_at>=t.stamp and i.purchased_at<t.stamp+make_interval(days=>h.window_days)
 order by i.id,t.stamp desc,t.page
 ), refunds as (
 select page,count(*)::int returns,sum(coalesce(a.ship_cost_per_order,0)+coalesce(a.return_cost_per_order,0)+case when payment_method='online' then round(total_amount*coalesce(a.payment_fee_pct,0)/100) else 0 end)::float8 as "returnCost",
 bool_or(a.return_cost_per_order is null or a.ship_cost_per_order is null) incomplete from back left join public.analytics_settings a on a.seller_id=app.current_seller_id() group by page)
 select page,coalesce(unverified,false) or coalesce(incomplete,false) unverified,used,remaining,expired,returns,"returnCost" from totals full join refunds using(page)`);
  const index = new Map(ledger.rows.map((r) => [r.page, r]));
  for (const t of trials) Object.assign(t, index.get(t.id) ?? {});
}

export function exhausted(old: Trial, history: Trial[]) {
  const finished = history.filter(
    (t) =>
      t.route === old.route &&
      t.focus_product === old.focus_product &&
      t.posted_at &&
      t.days <= 180 &&
      !t.pending &&
      t.days >= (t.window_days ?? 14),
  );
  return failed(old) && finished.length >= 2 && finished.slice(0, 2).every(failed);
}
export async function revise(db: PoolClient, id: string) {
  const page = (
    await db.query(
      'select id from public.hub_pages where id=$1 and active and route is not null for update',
      [id],
    )
  ).rows[0];
  if (!page) return null;
  const history = await results(db);
  const old = history.find((t) => t.id === id);
  if (!old) return null;
  if (exhausted(old, history)) return null;
  const issue = retry(old);
  if (!issue) return null;
  await db.query('update public.hub_pages set active=false where id=$1', [id]);
  const next = await createRoute(
    db,
    old.focus_product,
    issue,
    old.route,
    old.outlet,
    old.window_days ?? 14,
    { amount: 0, pct: 0, cap: 0, occasion: old.occasion ?? '' },
    id,
  );
  if (!next) throw Error('revision failed');
  return next;
}
