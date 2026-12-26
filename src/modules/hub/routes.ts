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
export function verdict(t: Trial) {
  if (!t.active) return 'مسیر متوقف شده است. خریدهای مربوط به درخواست‌های قبلی همچنان بررسی می‌شوند.';
  if (!t.stock) return 'کالای اصلی در دسترس نیست. انتشار را متوقف کن و گزینه موجود انتخاب کن.';
  if (!t.posted_at) return 'پیوند اختصاصی را یک‌بار در محل تعیین‌شده منتشر کن و ثبت انتشار را بزن.';
  if (t.gain == null) return 'بهای کالای فروش‌رفته کامل نیست. پیش از هر هزینه تازه آن را بررسی کن.';
  if (t.spend == null) return 'هزینه واقعی را ثبت کن. اگر رایگان بوده صفر وارد کن.';
  if (t.incentive && t.issued && t.gain <= t.spend + Number(t.commission ?? 0) + Number(t.reward) * t.issued)
    return 'هزینه و تعهد هدیه را با سود بررسی کن. فعلاً بودجه را بیشتر نکن.';
  if (t.spend > t.gain)
    return 'سود ثبت‌شده هزینه را پوشش نداده است. هزینه تازه را متوقف کن و نتیجه درخواست‌های باز را پیگیری کن.';
  if (t.exposure && t.exposure >= 30 && !t.views)
    return 'هیچ بازدید ثبت نشده. ابتدا پیوند را روی موبایل دیگری باز کن و بعد محل نمایش را تغییر بده.';
  if (t.views >= 30 && t.forms < 0.2 * t.views)
    return 'عنوان یا پیشنهاد را عوض کن. محل انتشار را ثابت نگه دار.';
  if (t.forms >= 15 && t.requests < t.forms * 0.5)
    return 'مخاطب فرم را شروع می‌کند. مسیر تماس و توضیح فروشگاه را بازبینی کن.';
  if (!t.requests)
    return t.days >= 7
      ? 'هفت روز بدون درخواست. محل دیگری را با پیوند تازه امتحان کن.'
      : 'از مسئول محل بخواه نمایش راهنما را تأیید کند. هزینه اضافه نکن.';
  if (t.pending) return 'هنوز فرصت خرید باز است. از بخش پیگیری به درخواست‌های سررسیدشده پاسخ بده.';
  if (!t.buyers) return 'خرید اول ثبت نشد. دلیل نخریدن را بپرس و پیش از تکرار، پیشنهاد را تغییر بده.';
  if (t.newcomers === 0)
    return 'خریداران قبلاً پرونده داشتند. برای رسیدن به افراد تازه، محل معرفی را تغییر بده.';
  return t.buyers >= 5 && t.gain > t.spend
    ? 'فقط یک آزمون هم‌اندازه در محل دوم تکرار کن. افزایش بودجه هنوز توجیه نشده است.'
    : 'شواهد محدود است. آزمایش را بدون افزایش هزینه ادامه بده.';
}
export function retry(t: Trial): Issue | null {
  if (!t.active || !t.stock || !t.posted_at || t.pending || t.spend == null || t.gain == null) return null;
  if (t.forms >= 15 && t.requests < t.forms / 2) return 'friction';
  if (t.views >= 30 && t.forms < t.views / 5) return 'attention';
  if (t.requests >= 3 && !t.buyers) return t.brief === 'trust' ? 'compare' : 'trust';
  return null;
}
export function recommend(history: Trial[], hasPartner: boolean) {
  const routes: Route[] = hasPartner
    ? ['partner', 'local', 'community', 'social', 'search']
    : ['local', 'community', 'search', 'social', 'partner'];
  const results = routes.map((route) => {
    const rows = history.filter((x) => x.route === route && x.posted_at);
    const mature = rows.filter((x) => x.days >= 7 && !x.pending && x.spend != null && x.gain != null);
    const net = mature.reduce(
      (sum, t) =>
        sum +
        Number(t.gain) -
        Number(t.spend) -
        Number(t.commission ?? 0) -
        Number(t.issued ?? 0) * Number(t.reward ?? 0),
      0,
    );
    const fresh = mature.reduce((sum, t) => sum + t.newcomers, 0);
    const last = rows[0];
    const avoid =
      last &&
      ((last.spend != null &&
        last.gain != null &&
        last.gain <
          last.spend + Number(last.commission ?? 0) + Number(last.issued ?? 0) * Number(last.reward ?? 0)) ||
        (last.days >= 7 && !last.requests));
    const weight = avoid ? -2 : net > 0 && fresh >= 5 ? 2 : rows.length ? 0 : 1;
    return { route, weight, net, fresh };
  });
  return results.sort((a, b) => b.weight - a.weight || b.fresh - a.fresh)[0];
}
export async function items(db: PoolClient) {
  return (
    await db.query<Product>(`with visible as (select id,name,sale_price,category_id,decision_cost from public.products where is_active and sale_price>0 order by name limit 300)
 select p.id,p.name,p.sale_price::float8 price,coalesce(pc.name,'') category,sum(i.quantity)::float8 stock,0 sold
 from visible p join public.inventory_events i on i.product_id=p.id left join public.product_categories pc on pc.id=p.category_id
 where p.decision_cost>0 and p.sale_price>p.decision_cost group by p.id,p.name,p.sale_price,pc.name having sum(i.quantity)>0 order by p.name,p.id`)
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
        `insert into public.hub_pages(title,alternate,detail,category,channel,theme,tool,window_days,route,outlet,brief,focus_product,incentive,max_rewards,occasion)
 select $1,$2,$3,$4,$5,'jade',$6,$7,$8,$9,$10,$11,$12,$13,$14 where exists(select from public.storefront_settings where enabled)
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
 earned as (select e.page,count(*)::int buyers,count(*) filter(where c.created_at>=h.created_at and c.created_at<=e.stamp)::int newcomers,
 sum(s.amount)::float8 sales,
 case when bool_and(s.net_profit is not null and exists(select from public.invoice_items it where it.invoice_id=s.invoice)
 and not exists(select from public.invoice_items it where it.invoice_id=s.invoice and coalesce(it.cost_price,0)<=0)) then sum(s.net_profit)::float8 end gain
 from eligible e join sale s using(customer_id) join public.customers c on c.id=e.customer_id join public.hub_pages h on h.id=e.page
 where e.last_rank=1 and h.route is not null group by e.page),
 asks as (select t.page,count(distinct t.customer_id)::int requests,
 count(distinct t.customer_id) filter(where s.purchased_at is null and t.stamp+make_interval(days=>t.days)>now())::int pending
 from touches t left join sale s using(customer_id) where t.page is not null and (s.purchased_at is null or s.purchased_at>=t.stamp) group by t.page),
 visits as (select page,count(*)::int views,count(*) filter(where opened)::int forms from public.hub_visits group by page)
 select h.incentive,h.max_rewards,h.occasion,h.cost_plan,h.linked_cost,l.gift_amount::float8 reward,l.commission_pct::float8 pct,
 (select count(*)::int from public.gift_claims g where g.link_id=h.incentive and g.status='gifted') issued,
 h.id,h.route,h.outlet,h.brief,h.active,h.posted_at::text,h.focus_product,h.title,h.spend::float8,h.exposure,
 floor(extract(epoch from now()-h.posted_at)/86400)::int days,coalesce(e.sales,0) sales,coalesce(e.newcomers,0) newcomers,
 case when e.buyers is null then 0 else e.gain end gain,coalesce(e.buyers,0) buyers,
 coalesce(a.requests,0) requests,coalesce(a.pending,0) pending,coalesce(v.views,0) views,coalesce(v.forms,0) forms,
 exists(select from public.products p where p.id=h.focus_product and p.is_active and p.sale_price>p.decision_cost and p.decision_cost>0 and (select sum(quantity) from public.inventory_events i where i.product_id=p.id)>0) stock
 from public.hub_pages h left join public.gift_links l on l.id=h.incentive left join earned e on e.page=h.id left join asks a on a.page=h.id left join visits v on v.page=h.id
 where h.route is not null order by h.created_at desc,h.id`,
    )
  ).rows;

  if (!trials.some((t) => t.pct)) return trials;
  const payments = (await db.query('select public.partner_report() payments')).rows[0].payments as {
    id: string;
    commission: number;
  }[];
  return trials.map((t) => ({
    ...t,
    commission: payments.find((x) => x.id === t.incentive)?.commission ?? 0,
  }));
}
