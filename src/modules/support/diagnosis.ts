import {rateLevel,type Level} from '../kpi/confidence.ts';
import {recentVolume} from '../kpi/volume.ts';
import type { PoolClient } from 'pg';
import type { Finding } from './finding';
type Period = {
  n: number;
  days: number;
  sales: number;
  buyers: number;
  repeat: number;
  identified: number;
  top: number;
  margin: number | null;
};
export type Warning = {
  level?:Level;
  topic: Finding['topic'];
  title: string;
  example: string;
  action: string;
  metric: string;
};
const fmt = (n: number) => n.toLocaleString('fa-IR', { maximumFractionDigits: 1 });
export function assess(previous: Period, current: Period, history: boolean, price:number|null=null) {
  const alerts: Warning[] = [];
  const level = !history
    ? 'empty'
    : [previous, current].some((p) => p.n < 10 || p.days < 4 || p.sales <= 0)
      ? 'limited'
      : 'comparable';
  if (level === 'comparable') {
    const add = (
      topic: Warning['topic'],
      title: string,
      from: number,
      to: number,
      unit: string,
      action: string,
      metric: string,
    ) => {
      alerts.push({
        topic,
        title,
        example: '۲۸ روز کامل اخیر در مقایسه با ۲۸ روز قبل · از ' + fmt(from) + ' به ' + fmt(to) + ' ' + unit,
        action,
        metric,
      });
    };
    const a = previous,
      b = current;
    const comparable=b.sales/(price??1);
    if (comparable <= a.sales * 0.8)
      add(
        'sales',
        price==null?'افت درآمد اسمی فروش':b.sales>=a.sales?'افت پنهان فروش با افزایش قیمت':'افت فروش به قیمت ثابت',
        a.sales,
        comparable,
        price==null?'تومان':'تومان به قیمت دوره قبل',
        'کامل بودن ثبت فروش و روزهای تعطیل را بررسی کنید.',
        price==null?'درآمد اسمی فروش در دوره مشابه':'فروش به قیمت ثابت و تعداد فاکتور',
      );
    if (comparable / b.n <= (a.sales / a.n) * 0.8)
      add(
        'basket',
        price==null?'افت میانگین مبلغ اسمی فاکتور':'افت سبد خرید به قیمت ثابت',
        a.sales / a.n,
        comparable / b.n,
        price==null?'تومان':'تومان به قیمت دوره قبل',
        'تعداد اقلام و تخفیف فاکتورهای دو دوره را مقایسه کنید.',
        'میانگین مبلغ فاکتور',
      );
    if (a.margin != null && b.margin != null && a.margin - b.margin >= 5)
      add(
        'margin',
        'افت حاشیه سود',
        a.margin,
        b.margin,
        'درصد',
        'قیمت خرید و تخفیف اقلام پرفروش را بازبینی کنید.',
        'حاشیه سود فروش',
      );
    if ([a, b].every((p) => p.buyers >= 10 && p.identified >= 0.8 * p.n)) {
      if (a.repeat / a.buyers - b.repeat / b.buyers >= 0.1)
        add(
          'return',
          'افت سهم مشتریان دارای چند خرید',
          (100 * a.repeat) / a.buyers,
          (100 * b.repeat) / b.buyers,
          'درصد',
          'فاصله طبیعی بین خریدها و علت مراجعه نکردن مشتریان را بررسی کنید.',
          'سهم خریداران با دست‌کم دو فاکتور در دوره',
        );
      if (b.top >= b.sales * 0.5)
        add(
          'risk',
          'تمرکز فروش روی سه مشتری',
          (100 * a.top) / a.sales,
          (100 * b.top) / b.sales,
          'درصد',
          'سفارش‌های غیرمعمول سه مشتری بزرگ را بررسی کنید.',
          'سهم سه مشتری اول از فروش',
        );
    }
  }
  return { level, alerts };
}
export async function diagnose(db: PoolClient, day: string) {
  const { rows } = await db.query<Period & { recent: boolean; history: boolean }>(
    `
WITH sales AS (
 SELECT i.purchased_at>=app.day_start($1::date-28) recent,
 (i.purchased_at at time zone 'Asia/Tehran')::date d, coalesce(lk.canonical,i.customer_id) customer_id,
 i.subtotal-i.discount_amount amount,i.net_profit,
 (select bool_and(it.cost_price>0) from public.invoice_items it where it.invoice_id=i.id and it.seller_id=i.seller_id) costed
 FROM public.v_valid_invoices i LEFT JOIN app.confirmed_customers() lk ON lk.sid=i.seller_id AND lk.alias_id=i.customer_id WHERE i.seller_id=app.current_seller_id() AND i.status='completed'
 AND i.purchased_at>=app.day_start($1::date-56) AND i.purchased_at<app.day_start($1::date)
), buyers AS (
 select recent,customer_id,count(*) n,sum(amount) amount from sales where customer_id is not null group by 1,2
)
select p.recent,count(s.d)::int n,count(distinct d)::int days,coalesce(sum(s.amount),0)::float8 sales,
count(s.customer_id)::int identified,
case when bool_and(coalesce(costed,false)) and count(net_profit)=count(s.d) then (100.0*sum(net_profit)/nullif(sum(s.amount),0))::float8 end margin,
(select count(*)::int from buyers b where b.recent=p.recent) buyers,
(select count(*)::int from buyers b where b.recent=p.recent and n>=2) repeat,
(select coalesce(sum(amount),0)::float8 from (select amount from buyers b where b.recent=p.recent order by amount desc limit 3) t) top,
exists(select from public.v_valid_invoices where seller_id=app.current_seller_id() and status='completed' and purchased_at<app.day_start($1::date+1)) history
from (values(false),(true)) p(recent) left join sales s using(recent) group by p.recent order by p.recent`,
    [day],
  );
  const result=assess(rows[0], rows[1], rows[0].history);
  if(result.level!=='comparable')return result;
  const r=await recentVolume(db,day);
  const checked=r.changed||r.price==null?result:assess(rows[0],rows[1],true,r.price);
  if(r.a.restock!=null&&r.a.restock<0)checked.alerts.unshift({topic:'margin',title:'زیان در تأمین مجدد',example:'سود با بهای جایگزینی در ۲۸ روز اخیر '+fmt(r.a.restock)+' تومان',action:'قیمت تأمین را پیش از تخفیف بازبینی کنید.',metric:'سود با بهای جایگزینی'});
  if(r.level==='mixed')checked.alerts.unshift({topic:'sales',title:'اختلاف در نشانه‌های رشد',example:'تغییر مبلغ فروش با ترکیب شعب، تعداد یا فاکتورهای عادی سازگار نیست.',action:'پیش از اقدام، سفارش‌های بزرگ و شعب مشترک را بررسی کنید.',metric:'تغییر فروش عادی'});
  for(const alert of checked.alerts){
    if(alert.topic==='return'){
      const [a,b]=rows.map(p=>rateLevel(p.repeat,p.buyers,p.identified/p.n));
      alert.level=a.lo==null||b.hi==null?'insufficient':a.lo>b.hi&&a.level==='ready'&&b.level==='ready'?'ready':'early';
    }else if(alert.title==='زیان در تأمین مجدد')alert.level='ready';
    else if(alert.topic==='sales'||alert.topic==='basket')alert.level=r.level;
    else alert.level=rows.every(p=>p.n>=30&&p.days>=10)?'ready':'early';
  }
  return checked;
}
