import {activity} from './history.ts';
import type { PoolClient } from 'pg';
import { eligible, groups, type Audience, type Person, type Plan, type Profile } from '../support/audience.ts';
import { industryKey } from '../support/industry-guides.ts';
import { marketLink, observations } from './watch.ts';

type Evidence = { reviewReason?:string; product?:string; id:string; label:string; kind:string; version:string; detail:string; margin?:number; extraPercent?:number };
type Source = {
  rival?:string; latest_id?:string; latest_at?:Date; latest_origin?:string;
  id:string; url:string; kind:string; observation:string|null; observed_at:Date|null;
  post_id:string|null; post_at:Date|null; price_toman:string|null;
};
type Offer = {
  tracking_id:string; product_id?:string; alert:string; availability:string; checked_at:Date;
  product_name:string; our_price:string; cost_price:string; competitor_price:string;
};
const num = (n:number)=>n.toLocaleString('fa-IR');
const fresh = (date:Date|null,now:number)=>!!date && +date<=now && +date>=now-7*86400000;

export function evidence(s:Source, offer:Offer|undefined, now=Date.now()): Evidence|null {
  const link=marketLink(s.url);
  if (!link || link.kind!==s.kind) return null;
  const base={id:s.id,label:s.rival||link.label};
  if (s.kind==='web' && offer?.alert==='competitor_lower' && offer.availability==='in_stock'
      && fresh(offer.checked_at,now) && +offer.our_price>+offer.competitor_price && +offer.competitor_price>0) {
    const margin=+offer.cost_price>0 ? +offer.competitor_price-Number(offer.cost_price) : undefined;
    const detail=offer.product_name.slice(0,100)+' · ما '+num(+offer.our_price)+' و رقیب '+num(+offer.competitor_price)+' تومان';
    // Extra units at the rival price to preserve gross profit, assuming unchanged unit cost.
    const extraPercent=margin && margin>0 ? Math.ceil(100*(+offer.our_price-Number(offer.competitor_price))/margin) : undefined;
    return {...base,product:offer.product_id,kind:'price',detail,margin,extraPercent,version:JSON.stringify([offer.tracking_id,offer.product_name,
      offer.our_price,offer.competitor_price,offer.cost_price])};
  }
  if (s.observation && Object.hasOwn(observations,s.observation) && fresh(s.observed_at,now))
    return {...base,kind:s.observation,detail:'مشاهده فروشگاه · '+observations[s.observation],
      version:JSON.stringify([s.observation,s.observed_at])};
  if (s.latest_id && fresh(s.latest_at??null,now))
    return {...base,kind:'verify',detail:(s.latest_origin==='image'?'تصویر':'پست تلگرام')+' نیاز به بررسی مشخصات کالا دارد',
      version:JSON.stringify(['review',s.latest_id])};
  if (s.kind==='telegram' && s.post_id && s.price_toman && fresh(s.post_at,now))
    return {...base,kind:'verify',detail:'مبلغ پست تلگرام هنوز با کالا تطبیق ندارد',
      version:JSON.stringify([s.post_id,s.post_at,s.price_toman])};
  return null;
}

export const latestSource = `SELECT s.*,e.id latest_id,e.occurred latest_at,e.origin latest_origin
  FROM public.market_sources s LEFT JOIN LATERAL (
    SELECT id,occurred,origin FROM public.market_events e
    WHERE e.seller_id=s.seller_id AND e.source_id=s.id AND origin IN ('image','channel','forward')
    AND occurred>=now()-interval '7 days' AND (price IS NOT NULL OR item IS NOT NULL OR tags<>'{}')
    ORDER BY occurred DESC,id DESC LIMIT 1) e ON true`;

type Counts={sold:number;missed:number;complete:boolean;days:number;stocked:boolean}[];
export function coverageIssue(rows:Counts|null) {
  if (!rows || rows.length!==2) return 'برای مقایسه، منبع را به یک کالای مشخص متصل کنید.';
  if (rows.some(r=>!r.complete)) return 'ابتدا کامل بودن ثبت فروش هر دو دوره را بررسی کنید.';
  if (rows.some(r=>r.days<3) || rows[0].days<0.8*rows[1].days)
    return 'روزهای دارای فروش برای مقایسه دو دوره کافی یا هم‌سطح نیستند.';
  if (rows.some(r=>!r.stocked)) return 'موجودی پایان دوره صفر یا نامشخص است. ابتدا موجودی را بررسی کنید.';
  return '';
}
export function marketTrend(counts:Counts|null,kind?:string) {
  if(!counts||coverageIssue(counts))return '';
  const [recent,prior]=counts;
  if (kind==='price' && prior.sold>=5 && recent.sold<=0.8*prior.sold)
    return 'تهدید احتمالی · فروش تعدادی از '+num(prior.sold)+' به '+num(recent.sold)+' رسید و قیمت رقیب پایین‌تر است. موجودی و کامل بودن ثبت را هم بررسی کنید.';
  if(recent.missed>=3 && recent.missed>=prior.missed+2)
    return 'فرصت احتمالی · درخواست بسته‌شده بدون خرید از '+num(prior.missed)+' به '+num(recent.missed)+' رسید. علت را پیش از تغییر قیمت بررسی کنید.';
  return '';
}

// RLS applies on every visit and again at each decision. Never trust a URL-supplied amount or group.
export async function marketEvidence(db:PoolClient,id:string,day:string) {
  if (!/^[0-9a-f]{8}(-[0-9a-f]{4}){3}-[0-9a-f]{12}$/.test(id)) return null;
  const s=(await db.query<Source>(latestSource+' WHERE s.id=$1',[id])).rows[0];
  if (!s) return null;
  const offer=s.kind==='web' ? (await db.query<Offer>(`
    SELECT a.* FROM public.competitor_alerts($1::date) a
    JOIN public.competitor_tracking t ON t.id=a.tracking_id AND t.seller_id=app.current_seller_id()
    JOIN public.competitor_connectors c ON c.seller_id=t.seller_id AND c.source=t.source
    WHERE t.source_url=$2 AND t.status='active' AND t.error_count=0 AND c.enabled AND c.adapter='web_page'
      AND a.alert='competitor_lower' AND a.availability='in_stock'
    ORDER BY a.checked_at DESC, t.id LIMIT 2`,[day,s.url])).rows : [];
  const current=evidence(s,offer.length===1 ? offer[0] : undefined);
  if (s.kind!=='web') return current;
  const rows=await activity(db,id,day);
  if(current?.kind==='price' && coverageIssue(rows)) return {...current,reviewReason:coverageIssue(rows),
    detail:current.detail+' · '+coverageIssue(rows),version:JSON.stringify(['coverage',current.version,coverageIssue(rows)])};
  const trend=marketTrend(rows,current?.kind);
  if(!trend) return current;
  if(current) return {...current,detail:current.detail+' · '+trend,version:JSON.stringify([current.version,trend])};
  return {id,label:s.rival||marketLink(s.url)?.label||'کالا',kind:'demand',detail:trend,version:JSON.stringify(['demand',trend])};
}

const tactics:Record<string,string>={
  demand:'سه درخواست بی‌نتیجه اخیر را از نظر موجودی، قیمت و تنوع دسته‌بندی کنید',
  shipping:'هزینه و زمان تحویل را پیش از پرداخت شفاف کنید',
  gift:'ارزش خرید بدون هدیه را با یک مزیت واقعی توضیح دهید',
  bundle:'قیمت دو قلم مکمل را جدا و در کنار هم نمایش دهید',
  collection:'دو مدل تازه را با مدل پرفروش قبلی مقایسه کنید',
  sample:'راهنمای انتخاب را کنار محصول بگذارید و پرسش‌های خریدار را ثبت کنید',
  stock:'موجودی واقعی و نزدیک‌ترین جایگزین را کنار هم نشان دهید',
  menu:'یک آیتم تازه را کنار گزینه آشنای هم‌قیمت معرفی کنید',
  hours:'در ساعت کم‌فروش یک ترکیب با قیمت فعلی در منو برجسته کنید',
  discount:'یک گزینه اقتصادی با قیمت فعلی کنار گزینه اصلی بگذارید',
};

export function responseFor(e:Evidence,p:Profile,pool:Person[],requested?:string) {
  const verify=e.kind==='verify'||!!e.reviewReason;
  const industry=industryKey(p.industry);
  const focus=/عطر|ادکلن|پرفیوم|perfume/i.test(p.niche+' '+p.industry+' '+e.detail) ? 'رایحه، غلظت و حجم عطر' :
    industry==='fashion' ? 'جنس، سایز و تن‌خور' : industry==='beauty' ? 'کاربرد، حجم و اصالت محصول' :
    industry==='cafe' ? 'اندازه سرو و ترکیبات منو' : 'مدل و مشخصات کالا';
  const priority:Audience[]=verify ? [] : e.kind==='bundle' ? ['Opportunity','repeat','VIP','inquiry','New','At Risk'] :
    ['stock','collection','menu','hours'].includes(e.kind) ? ['repeat','VIP','New','inquiry','Opportunity','At Risk'] :
    ['inquiry','At Risk','New','VIP','repeat','Opportunity'];
  const available=priority.filter(g=>eligible(pool,g,'observe',['mixed','credit'].includes(p.model)).length);
  available.push('prospect');
  const group=available.find(g=>g===requested)??available[0];
  const goal:Plan['goal']=verify?'convert':e.kind==='price'?'profit':
    ['VIP','repeat','At Risk'].includes(group)?'retain':group==='Opportunity'?'revenue':'convert';
  const context:Partial<Record<Audience,string>>={
    inquiry:'برای هر درخواست باز، اول مانع خرید را مشخص کنید. سپس', VIP:'یک گزینه مطابق آخرین خرید مشتری ارزشمند انتخاب کنید. سپس',
    repeat:'در مراجعه بعدی خریدار تکراری، انتخاب قبلی را مبنا بگیرید و', New:'برای خرید دوم، از مکمل اولین خرید شروع کنید و',
    'At Risk':'علت فاصله افتادن بین خریدها را از سوابق بررسی کنید. سپس', Opportunity:'کالای مکمل را براساس سبد قبلی انتخاب کنید و',
    prospect:'در اولین مراجعه، نیاز و بودجه را بپرسید و'
  };
  const margin=e.margin===undefined ? 'بهای قابل مقایسه کافی نیست. قیمت را ثابت نگه دارید.' :
    'سود ناخالص هر واحد در صورت هم‌قیمتی '+num(e.margin)+' تومان است. هزینه‌های جانبی لحاظ نشده‌اند.'+
      (e.extraPercent ? ' برای حفظ سود ناخالص قبلی با همین بهای واحد، فروش تعدادی باید حدود '+num(e.extraPercent)+'٪ بیشتر شود.' : '');
  const tactic=e.kind==='price' ? e.margin!==undefined && e.margin>0 && !p.noDiscount ?
    'در دو سناریوی قیمت، امکان جبران کاهش سود با حجم فروش و موجودی فعلی را بسنجید' :
    'قیمت را حفظ کنید و مزیت قابل اثبات خود را کنار محصول نمایش دهید' : tactics[e.kind];
  const action=e.reviewReason ? e.reviewReason+' فعلاً قیمت را تغییر ندهید.' : verify ? 'منبع را بررسی کنید و '+focus+' را با محصول خود بسنجید. فقط در صورت تطابق، مشاهده را ثبت کنید.' :
    context[group]+' '+tactic+'. مقایسه بر اساس '+focus+' باشد.';
  const metric=e.reviewReason?'تأیید کامل بودن ثبت و موجودی هر دو دوره':verify?'تعداد کالاهای واقعاً همسان':goal==='profit'?'سود ناخالص کالا':goal==='retain'?'تعداد خرید دوباره':
    goal==='revenue'?'تعداد فاکتورهای دارای کالای مکمل':'نسبت خرید به مراجعه';
  return {available,group,goal,action,metric,issue:(e.label+' · '+e.detail).slice(0,490),
    reason:e.detail+' · '+(!verify && e.kind==='price'?margin:'این نشانه به‌تنهایی اثبات افت فروش نیست.')+' · '+(verify?'بررسی داخلی':groups[group]),
    market:{id:e.id,version:e.version,...(verify?{reviewOnly:true}:{}),...(e.product?{product:e.product}:{})}};
}
