import {comparisonLevel} from './confidence.ts';
import {toLatinDigits} from '../../lib/digits.mjs';
import type { PoolClient } from 'pg';
import {isoToJalali,jalaliToIso} from '../../lib/jalali.mjs';

export function windows(day:string,span=6){
  const {jy,jm}=isoToJalali(day);
  const start=(back:number)=>{
    const n=jy*12+jm-1-back;
    return jalaliToIso(Math.floor(n/12),n%12+1,1);
  };
  return [0,span,12].map(offset=>({
    from:start(offset+span),until:start(offset),
    months:Array.from({length:span},(_,i)=>start(offset+span-i))
  }));
}
type Item={id:string;name:string;group:string;q:number;v:number};
type Period={limit:number|null;special:number;ordinary:number;median:number;largest:number;restock:number|null;fresh:number;sales:number;profit:number|null;orders:number;buyers:number;known:number;days:number;units:number;items:Item[];branches:Record<string,number>;months:number;industry:string;repeat:number;adjust:boolean};
export const change=(value:number,base:number)=>base>0?value/base-1:null;
type Window=ReturnType<typeof windows>[number];

// Only a trusted deployment can supply a vetted, single-base industry series.
// Each observation is keyed by the ISO first day of a Persian month.
export function reference(industry:string,a:Window,b:Window,raw?:string){
  if(!raw||!industry||industry==='other')return null;
  try{
    const s=JSON.parse(raw)?.[industry];
    if(!s?.base||typeof s.source!=='string'||!s.source.startsWith('https://')||!s.values)return null;
    const avg=(w:Window)=>w.months.reduce((t,m)=>{
      const n=s.values[m];
      return Number.isFinite(n)&&n>0?t+n:NaN;
    },0)/w.months.length;
    const factor=avg(a)/avg(b);
    return Number.isFinite(factor)&&factor>0?{factor,source:new URL(s.source).hostname}:null;
  }catch{return null}
}
// Use only unambiguous, explicit package sizes. Never turn count into weight.
export function physical(p:Period){
 const unit=p.industry==='jewelry'?'گرم':['beauty','perfume'].includes(p.industry)?'میلی‌لیتر':null;
 if(!unit||!p.items.length)return null;
 let total=0,value=0;
 for(const x of p.items){
   const name=toLatinDigits(x.name).replaceAll('٫','.');
   const hits=[...name.matchAll(/(?:^|\s)(\d+(?:\.\d+)?)\s*(میلی[‌ ]?لیتر|ml|گرم|g)(?=$|\s)/gi)];
   if(hits.length!==1||/[×+*]|\d\s*(بسته|عددی|تایی)|\d\s*x\s*\d/i.test(name))return null;
   const [,n,u]=hits[0];
   if((/^(?:g|گرم)$/i.test(u))!==(unit==='گرم')||!(Number(n)>0))return null;
   total+=Number(n)*x.q;
   value+=x.v;
 }
 return Math.abs(p.sales-value)<1&&Number.isFinite(total)?{unit,total}:null;
}
export function compare(a:Period,b:Period,w:Window,base:Window,raw?:string){
  const index=new Map(b.items.map(x=>[x.id,x]));
  let now=0,old=0,newAtOld=0,oldAtNew=0,qty=0,prevQty=0;
  const common=[];
  for(const x of a.items){
    const y=index.get(x.id);
    if(!y||x.v<=0||y.v<=0||x.q<=0||y.q<=0)continue;
    now+=x.v;old+=y.v;newAtOld+=y.v*x.q/y.q;oldAtNew+=x.v*y.q/x.q;
    qty+=x.q;prevQty+=y.q;
    common.push({name:x.name,group:x.group,delta:x.q-y.q,loss:(y.q-x.q)*y.v/y.q});
  }
  const coverage=Math.min(now/(a.sales||1),old/(b.sales||1),1);
  const enough=[a,b].every(p=>p.orders>=10&&p.days>=3&&p.sales>0&&p.months===w.months.length);
  const matched=common.length>=3&&coverage>=.6;
  const fallback=enough&&!matched?reference(a.industry,w,base,raw):null;
  // Fisher price relative, weighted using both periods' quantities.
  const price=!enough?null:matched?Math.sqrt(oldAtNew/old*now/newAtOld):fallback?.factor??null;
  const nominal=change(a.sales,b.sales);
  const ordinary=a.limit!=null&&b.limit!=null?change(a.ordinary,b.ordinary):null;
  const real=price?change(a.sales/price,b.sales):null;
  const profit=price&&a.profit!=null&&b.profit!=null?a.profit/price-b.profit:null;
  const units=change(qty,prevQty);
  const pa=physical(a),pb=physical(b);
  const physicalChange=pa&&pb&&pa.unit===pb.unit?{unit:pa.unit,now:pa.total,old:pb.total,delta:change(pa.total,pb.total)}:null;
  const same=Object.keys(a.branches).filter(k=>b.branches[k]>0&&k!=='unknown');
  const sameStore=same.length?change(same.reduce((s,k)=>s+a.branches[k],0),same.reduce((s,k)=>s+b.branches[k],0)):null;
  const changed=Object.keys({...a.branches,...b.branches}).some(k=>!a.branches[k]||!b.branches[k]);
  const buyers=Math.abs(a.known/a.orders-b.known/b.orders)<=.1&&a.known>=.7*a.orders&&b.known>=.7*b.orders?change(a.buyers,b.buyers):null;
  const conflict=changed||(ordinary!=null&&nominal!=null&&((ordinary<=0&&nominal>0)||(ordinary>=0&&nominal<0)))||
    (physicalChange?.delta!=null&&real!=null&&physicalChange.delta*real<0);
  const level=comparisonLevel(real!=null,conflict,Math.min(a.orders,b.orders),Math.min(a.days,b.days),coverage);
  return {w,base,a,b,level,ordinary,physicalChange,nominal,price,real,profit,coverage,matched:common.length,source:fallback?.source,
    orders:change(a.orders,b.orders),buyers,units,days:change(a.days,b.days),sameStore,changed,
    daily:price?change(a.sales/price/a.days,b.sales/b.days):null,
    mix:enough&&matched&&units!=null?(now/old/price!)/(1+units)-1:null,
    lost:common.filter(x=>x.delta<0).sort((x,y)=>y.loss-x.loss).slice(0,3),
    hidden:real!=null&&real<0&&nominal!=null&&nominal>=0};
}

// Aggregate invoice headers before joining lines, so orders, customers and profit
// cannot be multiplied by basket size. Split final invoice discounts pro rata.
const periodsSql=`
WITH bounds AS (SELECT * FROM unnest($1::date[],$2::date[]) WITH ORDINALITY w(lo,hi,k)),
branch AS (SELECT min(b.name) name,r.invoice_id FROM public.discovery_branches() b CROSS JOIN LATERAL public.discovery_receipts(b.name) r GROUP BY r.invoice_id),
sales AS MATERIALIZED (
 SELECT w.k,i.id,i.seller_id,coalesce(lk.canonical,i.customer_id) customer_id,(i.purchased_at AT TIME ZONE app.business_tz())::date d,
  i.subtotal-i.discount_amount amount,i.net_profit profit,coalesce(b.name,'unknown') branch
 FROM bounds w JOIN public.v_valid_invoices i ON i.purchased_at>=app.day_start(w.lo) AND i.purchased_at<app.day_start(w.hi)
 LEFT JOIN app.confirmed_customers() lk ON lk.sid=i.seller_id AND lk.alias_id=i.customer_id
 LEFT JOIN branch b ON b.invoice_id=i.id
 WHERE i.seller_id=app.current_seller_id() AND i.status='completed'
), caps AS (
 SELECT k,app.order_limit(count(*),percentile_cont(ARRAY[.25,.5,.75]) WITHIN GROUP(ORDER BY amount)) ceiling,
 percentile_cont(.5) WITHIN GROUP(ORDER BY amount) med FROM sales WHERE amount>0 GROUP BY k
), lines AS (
 SELECT s.k,s.id,s.amount,l.product_id,l.quantity,l.cost_price,greatest(l.unit_price*l.quantity-l.discount_amount,0) v,
 sum(greatest(l.unit_price*l.quantity-l.discount_amount,0)) OVER(PARTITION BY s.k,s.id) total
 FROM sales s JOIN public.invoice_items l ON l.invoice_id=s.id AND l.seller_id=s.seller_id
), costs AS (
 SELECT l.k,count(DISTINCT l.id) n,bool_and(l.cost_price>0) ok,
 sum(l.quantity*(p.replacement_cost-l.cost_price)) FILTER(WHERE recent) gap,
 count(*) FILTER(WHERE recent) fresh,count(*) all_lines
 FROM lines l JOIN public.products p ON p.id=l.product_id AND p.seller_id=app.current_seller_id()
 CROSS JOIN LATERAL(SELECT p.replacement_cost>0 AND p.replacement_cost_at BETWEEN $4::date-30 AND $4::date recent) f GROUP BY l.k
), items AS (
 SELECT k,product_id,sum(quantity) q,sum(amount*v/nullif(total,0)) v FROM lines WHERE total>0 AND amount>0 GROUP BY 1,2
), products AS (
 SELECT i.k,sum(i.q) units,jsonb_agg(jsonb_build_object('id',p.id,'name',p.name,'group',c.name,'q',q,'v',v)) items
 FROM items i JOIN public.products p ON p.id=i.product_id AND p.seller_id=app.current_seller_id()
 LEFT JOIN public.product_categories c ON c.id=p.category_id AND c.seller_id=p.seller_id GROUP BY i.k
), visits AS (
 SELECT k,customer_id,count(*) n FROM sales WHERE customer_id IS NOT NULL GROUP BY 1,2
), branches AS (SELECT k,branch,sum(amount) v FROM sales GROUP BY 1,2)
SELECT jsonb_build_object('industry',coalesce((SELECT industry_key FROM public.business_profiles WHERE seller_id=app.current_seller_id()),
 (SELECT industry FROM public.sellers WHERE id=app.current_seller_id())),
 'adjust',coalesce((SELECT inflation_adjust FROM public.analytics_settings WHERE seller_id=app.current_seller_id()),false),
 'limit',cap.ceiling,'median',cap.med,'special',count(*) FILTER(WHERE amount>cap.ceiling),
 'ordinary',coalesce(sum(amount) FILTER(WHERE cap.ceiling IS NULL OR amount<=cap.ceiling),0),
 'largest',max(amount),'fresh',coalesce(cx.fresh::numeric/nullif(cx.all_lines,0),0),
 'restock',CASE WHEN count(s.id)=cx.n AND cx.ok AND count(s.profit)=count(s.id) AND cx.fresh=cx.all_lines THEN sum(s.profit)-cx.gap END,
 'orders',count(s.id),'days',count(DISTINCT d),'buyers',count(DISTINCT customer_id),'known',count(customer_id),
 'months',count(DISTINCT width_bucket(d,$3::date[])),
 'sales',coalesce(sum(amount),0),'profit',CASE WHEN count(s.profit)=count(s.id) AND count(s.id)=cx.n AND cx.ok THEN sum(s.profit) END,
 'repeat',(SELECT count(*) FROM visits v WHERE v.k=w.k AND n>1),
 'items',coalesce(p.items,'[]'),'units',coalesce(p.units,0),
 'branches',coalesce((SELECT jsonb_object_agg(branch,v) FROM branches b WHERE b.k=w.k),'{}')) data
 FROM bounds w LEFT JOIN sales s ON w.k=s.k LEFT JOIN caps cap ON cap.k=w.k LEFT JOIN costs cx ON cx.k=w.k LEFT JOIN products p ON p.k=w.k GROUP BY w.k,cap.ceiling,cap.med,cx.gap,cx.fresh,cx.all_lines,cx.n,cx.ok,p.items,p.units ORDER BY w.k`;

async function periods(db:PoolClient,w:Window[],day:string){
 const {rows}=await db.query<{data:Period}>(periodsSql,[w.map(x=>x.from),w.map(x=>x.until),w.flatMap(x=>x.months).sort(),day]);
 return rows.map(r=>r.data);
}
export async function recentVolume(db:PoolClient,day:string){
 const date=(d:number)=>new Date(Date.parse(day)-86400000*d).toISOString().slice(0,10);
 const w=[0,28].map(d=>({from:date(d+28),until:date(d),months:[date(d+28)]}));
 const [a,b]=await periods(db,w,day);
 return compare(a,b,w[0],w[1]);
}
export async function volume(db:PoolClient,day:string,span=6){
 const w=windows(day,span);
 const [a,b,c]=await periods(db,w,day);
 const source=process.env.KIMIA_MONTHLY_CPI;
 return {prior:compare(a,b,w[0],w[1],source),year:compare(a,c,w[0],w[2],source)};
}

export function advice(r:ReturnType<typeof compare>,year:ReturnType<typeof compare>){
 if(r.a.restock!=null&&r.a.restock<0)return 'در قیمت فعلی تأمین، سود فروش منفی می‌شود. پیش از تخفیف بهای خرید مجدد را بررسی کنید.';
 if(r.ordinary!=null&&r.nominal!=null&&r.nominal>0&&r.ordinary<=0)return 'با کنار گذاشتن فاکتورهای استثنایی، مبلغ فروش عادی رشد نکرده است. تکرار سفارش‌های بزرگ را بررسی کنید.';
 if(r.real==null)return 'افزایش مبلغ را رشد تقاضا حساب نکنید. ثبت فاکتورهای کامل و کد ثابت برای هر مدل و اندازه را بررسی کنید.';
 const season=year.real==null?' اثر فصل هنوز قابل بررسی نیست.':(r.real<0)!==(year.real<0)?' روند نسبت به پارسال متفاوت است. فصل و مناسبت‌ها را بررسی کنید.':'';
 const flag=r.source?'برآورد تقریبی صنفی است. ':r.hidden?'مبلغ فروش افت نکرده، اما فروش به قیمت ثابت کمتر شده است. ':r.real<0?'فروش به قیمت ثابت کاهش یافته است. ':'';
 if(r.physicalChange?.delta!=null&&r.physicalChange.delta<0)return flag+'مقدار فروخته‌شده بر حسب '+r.physicalChange.unit+' افت کرده است. حجم هر خرید را بررسی کنید.'+season;
 if(r.changed)return flag+'ابتدا فروش شعب مشترک را جدا بررسی کنید.'+season;
 if(r.real<0&&r.daily!=null&&r.daily>=0)return flag+'تعداد روزهای فروش کمتر شده است. تعطیلی یا نقص ثبت را بررسی کنید.'+season;
 if(r.level==='mixed')return flag+'نشانه‌ها هم‌جهت نیستند. پیش از اقدام، ترکیب کالا و سفارش‌ها را با مربی بررسی کنید.';
 if(r.buyers!=null&&r.buyers<0)return flag+'تعداد خریداران شناسایی‌شده کمتر شده است. ابتدا مشتریان دوره قبل را که برنگشته‌اند بررسی کنید.'+season;
 if(r.a.industry==='cafe'&&r.orders!=null&&r.orders<0)return flag+'تعداد سفارش کمتر شده است. ساعات کم‌فروش و مراجعه مجدد را بررسی کنید.'+season;
 if(r.lost.length&&r.units!=null&&r.units<0)return flag+'موجودی و قیمت «'+r.lost[0].name+'» را پیش از هر تخفیف بررسی کنید.'+season;
 return flag+(r.orders!=null&&r.orders<0?'تعداد فاکتورها کمتر شده است. مراجعه‌های بدون خرید را بررسی کنید.':'برای تصمیم بعدی، تعداد فروش و حاشیه سود را کنار هم ببینید.')+season;
}

// Within-campaign differences, using the same assignment windows as uplift.
// Do not add results for campaigns whose audiences can overlap.
export async function campaignVolume(db:PoolClient,day:string){
 return (await db.query<{title:string;campaign:string;treated:number;control:number;estimate:number|null;nominal:number;uncertainty:number|null}>(`
 WITH recent AS (
 SELECT id,starts_at,starts_at+make_interval(days=>attribution_window_days) finish
 FROM public.campaigns WHERE seller_id=app.current_seller_id() AND status IN ('running','completed','measured')
 AND starts_at>=app.day_start($1::date-360) AND starts_at+make_interval(days=>attribution_window_days)<=app.day_start($1::date)
 ORDER BY starts_at DESC,id LIMIT 12
 ), factors AS MATERIALIZED (
 SELECT period,to_today FROM public.real_sales_by_period($1::date-1,12) WHERE EXISTS(SELECT FROM recent)
 ), person AS (
 SELECT c.id,c.starts_at,a.group_name,a.customer_id,
 coalesce(sum(i.subtotal-i.discount_amount),0) amount,
 coalesce(sum((i.subtotal-i.discount_amount)*f.to_today),0) adjusted,
 count(i.id)=count(f.to_today) measured
 FROM recent c JOIN public.campaign_assignments a ON a.campaign_id=c.id AND a.seller_id=app.current_seller_id()
 LEFT JOIN public.v_valid_invoices i ON i.seller_id=a.seller_id AND i.customer_id=a.customer_id AND i.status='completed'
 AND i.purchased_at>=c.starts_at AND i.purchased_at<c.finish
 LEFT JOIN factors f ON f.period=($1::date-1-(i.purchased_at AT TIME ZONE app.business_tz())::date)/30
 WHERE a.group_name IN ('treatment','control') GROUP BY 1,2,3,4
 ), arms AS (
 SELECT id,starts_at,group_name,count(*)::int n,avg(amount) amt,avg(adjusted) val,var_samp(adjusted)/count(*) variance,bool_and(measured) ok
 FROM person GROUP BY 1,2,3
 )
 SELECT t.id campaign,(SELECT name FROM public.campaigns WHERE id=t.id AND seller_id=app.current_seller_id()) title,t.n treated,c.n control,(t.amt-c.amt)::float8 nominal,
 CASE WHEN t.ok AND c.ok AND least(t.n,c.n)>=10 THEN (t.val-c.val)::float8 END estimate,
 CASE WHEN t.ok AND c.ok AND least(t.n,c.n)>=10 THEN (1.96*sqrt(t.variance+c.variance))::float8 END uncertainty
 FROM arms t JOIN arms c USING(id) WHERE t.group_name='treatment' AND c.group_name='control' ORDER BY t.starts_at DESC,t.id
 `,[day])).rows;
}

// Same invoices and wallet treatment as the goal. Missing or stale costs do
// not become zero. Preserve paid profit and target achievement unchanged.
export async function replacementGoal(db:PoolClient,start:string,day:string){
 return (await db.query<{orders:number;covered:number;profit:number|null}>(`
 WITH receipts AS (
 SELECT i.id,i.net_profit FROM public.v_valid_invoices i
 WHERE i.seller_id=app.current_seller_id() AND i.status='completed'
 AND i.purchased_at>=app.day_start($1::date) AND i.purchased_at<app.day_start($2::date+1)
 ), estimates AS (
 SELECT r.id,r.net_profit-sum(l.quantity*(p.replacement_cost-l.cost_price)) adjusted,
 bool_and(coalesce(l.cost_price>0 AND p.replacement_cost>0 AND p.replacement_cost_at BETWEEN $2::date-30 AND $2::date,false)) ok
 FROM receipts r LEFT JOIN public.invoice_items l ON l.invoice_id=r.id AND l.seller_id=app.current_seller_id()
 LEFT JOIN public.products p ON p.id=l.product_id AND p.seller_id=l.seller_id GROUP BY r.id,r.net_profit
 )
 SELECT count(*)::int orders,count(*) FILTER(WHERE ok AND adjusted IS NOT NULL)::int covered,
 CASE WHEN bool_and(ok) AND count(adjusted)=count(*) THEN sum(adjusted)::float8 END profit FROM estimates`,[start,day])).rows[0];
}
