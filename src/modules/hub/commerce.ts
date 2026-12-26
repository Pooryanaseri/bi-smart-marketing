import type { PoolClient } from 'pg';
import { economics, type Route, type Trial } from './routes.ts';
import type { Product } from '../studio/copy.ts';
import type { Issue } from '../studio/brief.ts';
import { draft } from '../studio/brief.ts';
export const barriers = {
  budget: 'قیمت',
  payment: 'شرایط پرداخت',
  choice: 'تردید در انتخاب',
  stock: 'نبود موجودی',
  trust: 'اعتماد',
  consult: 'نیاز به مشورت',
  time: 'زمان نامناسب',
};
export type Barrier = keyof typeof barriers;
export function reply(
  x: {
    stage: string;
    product: string;
    stock: boolean | null;
    barrier?: Barrier | null;
    outcome: string;
    alternative?: string | null;
    next_day: string;
  },
  day: string,
) {
  if (x.stage === 'lost' || x.next_day > day) return null;
  const why =
    x.stock === false
      ? 'stock'
      : x.barrier ||
        (x.outcome === 'too_expensive'
          ? 'budget'
          : x.outcome === 'out_of_stock'
            ? 'stock'
            : x.stage === 'compare'
              ? 'choice'
              : x.stage === 'later'
                ? 'time'
                : 'consult');
  const alt = x.alternative
    ? ' می‌خوای ' + x.alternative + ' رو هم با هم بررسی کنیم؟'
    : ' حدود بودجه‌ت رو می‌گی تا گزینه مناسب رو بررسی کنم؟';
  return (
    'سلام، درباره «' +
    x.product +
    '» که پرسیدی، ' +
    {
      budget: 'اگه قیمت برات بالاست، انتخاب رو از بودجه خودت شروع کنیم.' + alt,
      payment: 'چه مبلغی برای پرداخت اول برات مناسبه؟ شرایط قابل ارائه رو بررسی کنم و خبر بدم؟',
      stock: 'دوست داری وقتی موجود شد خبرت کنم؟' + (x.alternative ? alt : ''),
      choice: 'بین قیمت و ویژگی‌های مدل کدوم برات مهم‌تره؟' + (x.alternative ? alt : ''),
      trust: 'قبل از تصمیم چه مدرکی یا چه توضیحی خیالت رو راحت می‌کنه؟',
      consult: 'برای مشورت، قیمت و مشخصاتش رو یکجا برات بفرستم؟',
      time: 'الان وقت خوبیه یا زمان دیگه‌ای رو ترجیح می‌دی؟',
    }[why]
  );
}
type Play = { route: Route; days: number; focus: string; issue: Issue };
export function play(trade: string): Play {
  const aliases: Record<string, string> = {
    پوشاک: 'fashion',
    طلا: 'jewelry',
    طلافروشی: 'jewelry',
    'طلا و جواهر': 'jewelry',
    آرایشگاه: 'salon',
    رستوران: 'restaurant',
    کافه: 'cafe',
    'لوازم خانگی': 'home',
    سوپرمارکت: 'grocery',
  };
  switch (aliases[trade.replace(/[‌ ]/g, '')] ?? aliases[trade] ?? trade) {
    case 'jewelry':
      return {
        route: 'partner',
        days: 30,
        focus: 'برای هدیه، وزن، اجرت و مبلغ نهایی رو با هم بررسی کنیم؟',
        issue: 'trust',
      };
    case 'fashion':
    case 'kids':
      return {
        route: 'social',
        days: 14,
        focus: 'اندازه، جنس و ست مناسب خودت رو پیدا کن.',
        issue: 'compare',
      };
    case 'beauty':
    case 'salon':
      return {
        route: 'social',
        days: 14,
        focus: 'نمونه‌کار و زمان مناسب رو قبل از رزرو بپرس.',
        issue: 'trust',
      };
    case 'restaurant':
    case 'cafe':
    case 'confectionery':
      return {
        route: 'community',
        days: 7,
        focus: 'چند نفرید؟ انتخاب مناسب جمع‌تون رو بپرس.',
        issue: 'explore',
      };
    case 'home':
    case 'electronics':
    case 'furniture':
      return {
        route: 'search',
        days: 30,
        focus: 'قبل خرید، شرایط ضمانت و هزینه نهایی رو بپرس.',
        issue: 'compare',
      };
    case 'fresh':
    case 'grocery':
      return {
        route: 'local',
        days: 7,
        focus: 'برای خرید این هفته، قیمت و موجودی امروز رو بپرس.',
        issue: 'compare',
      };
    default:
      return { route: 'local', days: 14, focus: '', issue: 'explore' };
  }
}
export type Vote = { route: Route; approach: 'gift' | 'guide' };
export async function context(db: PoolClient) {
  const r = (
    await db.query(`select coalesce(b.industry_key,s.industry,'other') trade,
 v.shared_at>now()-interval '90 days' participating, v.route shared,
 case when v.trade=coalesce(b.industry_key,s.industry) then public.acquisition_peers() end peer,
 (app.gift_gate(s.id,1)->>'avg_profit')::float8 average
 from public.sellers s left join public.business_profiles b on b.seller_id=s.id left join public.acquisition_votes v on v.seller_id=s.id where s.id=app.current_seller_id()`)
  ).rows[0];
  return {
    ...play(r.trade),
    trade: String(r.trade),
    participating: !!r.participating,
    shared: !!r.shared,
    peer: r.peer as Vote | null,
    average: Number(r.average),
  };
}
export function winner(history: Trial[]) {
  const score = new Map<string, { vote: Vote; buyers: number; gain: number }>();
  for (const t of history) {
    if (!t.posted_at || t.pending || t.days < (t.window_days ?? 14) || t.days > 180) continue;
    const vote: Vote = { route: t.route, approach: t.incentive ? 'gift' : 'guide' };
    const k = vote.route + vote.approach;
    const row = score.get(k) ?? { vote, buyers: 0, gain: 0 };
    row.buyers += t.newcomers;
    row.gain += economics(t).safe ?? -Infinity;
    score.set(k, row);
  }
  return [...score.values()]
    .filter((x) => x.buyers >= 5 && x.gain > 0)
    .sort((a, b) => b.gain / b.buyers - a.gain / a.buyers)[0]?.vote;
}
export async function share(db: PoolClient, trade: string, vote?: Vote) {
  await db.query('delete from public.acquisition_votes');
  if (trade && trade !== 'other')
    await db.query(
      'insert into public.acquisition_votes(demo,trade,route,approach) select is_demo,$1,$2,$3 from public.sellers where id=app.current_seller_id()',
      [trade, vote?.route ?? null, vote?.approach ?? null],
    );
}
export type Item = Product & { margin?: number; companion?: string | null; joint?: number | null };
export function offer(p: Item, list: Item[], avg: number, issue: Issue) {
  const pair = list
    .filter(
      (q) =>
        q.id !== p.id && p.category && q.category === p.category && Number(q.stock) > 0 && q.price < p.price,
    )
    .sort((a, b) => b.price - a.price)[0];
  const bundle = list.find(
    (q) => q.id === p.companion && q.id !== p.id && Number(q.stock) > 0 && Number(q.margin) > 0,
  );
  const gift =
    Number(p.stock) >= 2 && avg > 0 && Number(p.margin) > 0 && issue !== 'friction'
      ? Math.floor(Math.min(1e10, avg * 0.1, Number(p.margin) * 0.1))
      : 0;
  return {
    gift,
    cap: Math.min(5, Math.floor(Number(p.stock))),
    text:
      bundle && Number(p.joint) >= 3 && ['explore', 'attention'].includes(issue)
        ? 'پیشنهاد خرید مشترک با ' +
          bundle.name +
          ' بر اساس ' +
          Number(p.joint).toLocaleString('fa-IR') +
          ' فاکتور در ۹۰ روز · جمع قیمت بدون تخفیف ' +
          (p.price + bundle.price).toLocaleString('fa-IR') +
          ' تومان'
        : pair && ['compare', 'substitute'].includes(issue)
          ? 'گزینه ارزان‌تر · ' +
            pair.name +
            ' با اختلاف ' +
            (p.price - pair.price).toLocaleString('fa-IR') +
            ' تومان'
          : issue === 'trust'
            ? 'پیشنهاد بدون تخفیف · بررسی مشخصات و قیمت نهایی پیش از خرید'
            : 'راهنمای رایگان انتخاب متناسب با بودجه',
  };
}
export type Need = { product: string; reason: string; prior?: number; total: number };
export async function opportunities(db: PoolClient) {
  return (
    await db.query<Need>(`with missed as (
 select coalesce(p.name,q.product_text) product,coalesce(h.barrier,q.outcome) reason,
 q.created_at,row_number() over(partition by (q.created_at>=now()-interval '30 days'),coalesce(q.customer_id,q.id),coalesce(p.name,q.product_text) order by q.created_at desc) rn
 from public.inquiries q left join public.products p on p.id=q.product_id left join public.hub_contacts h on h.inquiry_id=q.id
 where q.created_at between now()-interval '60 days' and now() and q.status<>'converted' and q.outcome<>'bought' and not exists(select from public.v_valid_invoices v where v.customer_id=q.customer_id and v.status='completed' and v.purchased_at>=q.created_at))
 select product,reason,count(*) filter(where created_at>=now()-interval '30 days')::int total,
 count(*) filter(where created_at<now()-interval '30 days')::int prior from missed where rn=1 and product is not null group by 1,2 having count(*) filter(where created_at>=now()-interval '30 days')>0 order by total desc,product,reason limit 40`)
  ).rows;
}
export function tailor(
  pack: { p: Product; kind: Issue; days: number; why: string } | null,
  ctx: Play,
  list: Item[],
  needs: Need[],
  history: Trial[],
) {
  if (!pack) return null;
  const need = needs.find((d) => d.product === pack.p.name);
  const kind =
    need?.reason === 'budget'
      ? 'compare'
      : need?.reason === 'payment' || need?.reason === 'trust'
        ? 'trust'
        : pack.kind === 'explore'
          ? ctx.issue
          : pack.kind;
  const focus = need?.reason === 'payment' ? 'قبل از انتخاب، شرایط پرداخت رو بپرس.' : ctx.focus;
  const brief = draft(kind, pack.p, list, 'instagram', focus);
  if (!brief) return null;
  return {
    ...pack,
    kind,
    brief,
    days: history.some((t) => t.focus_product === pack.p.id && t.buyers)
      ? pack.days
      : ctx.focus
        ? ctx.days
        : pack.days,
  };
}
export function insight(needs: Need[]) {
  const d = needs.find((x) => x.total >= 3);
  if (!d) return '';
  const why =
    barriers[d.reason as Barrier] ??
    ({ too_expensive: 'قیمت', out_of_stock: 'موجودی', thinking: 'تردید' } as Record<string, string>)[
      d.reason
    ] ??
    'بررسی علت';
  return (
    d.product +
    ' · ' +
    d.total.toLocaleString('fa-IR') +
    ' درخواست بدون خرید در ۳۰ روز، دوره قبل ' +
    (d.prior ?? 0).toLocaleString('fa-IR') +
    ' · ' +
    why +
    ' · ' +
    (d.reason === 'stock' || d.reason === 'out_of_stock'
      ? 'قبل از تبلیغ، تأمین یا جایگزین را بررسی کن.'
      : d.reason === 'payment'
        ? 'شرایط پرداخت قابل ارائه را روشن کن.'
        : 'قیمت نهایی و گزینه مشابه را شفاف کن.')
  );
}
