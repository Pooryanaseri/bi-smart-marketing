import {labels,guidance} from '@/modules/kpi/confidence';
import {Suspense} from 'react';
import Link from 'next/link';
import {analyticsAsOf} from '@/lib/as-of';
import {seesOwnerViews,type TenantClaims} from '@/lib/auth';
import {withTenant} from '@/lib/db';
import {faDate,faDec,faInt,faTomanCompact as money} from '@/lib/format';
import {volume,advice,replacementGoal} from '@/modules/kpi/volume';

type Report=Awaited<ReturnType<typeof volume>>['prior'];
type Props={start?:Promise<string>|string;claims:TenantClaims;mode?:'today'|'detail'|'goal'|'coach'|'customers'|'products'|'forecast'|'decision'};
const pct=(v:number|null)=>v==null?'نامشخص':faDec(v*100)+'٪';
const margin=(p:Report['a'])=>p.sales>0&&p.profit!=null?pct(p.profit/p.sales):'نامشخص';
const period=(w:Report['w'])=>faDate(w.from)+' تا '+faDate(new Date(Date.parse(w.until)-86400000).toISOString().slice(0,10));
function Comparison({r}:{r:Report}){
 const {a,b}=r;
 return <>
  <p>{period(r.w)} در مقایسه با {period(r.base)}</p>
  <p>فروش خالص کالا و خدمات از {money(b.sales)} به {money(a.sales)} رسید. تغییر اسمی {pct(r.nominal)} · تغییر قیمت {pct(r.price==null?null:r.price-1)} · <strong>تغییر واقعی {pct(r.real)}</strong></p>
  {r.real==null?<p>برای تعدیل، هر ماه باید فروش ثبت شده باشد. در هر دوره دست‌کم ۱۰ فاکتور و ۳ روز فروش و در هر دو دوره حداقل ۳ کالای مشترک با پوشش ۶۰٪ مبلغ لازم است. شاخص معتبر جایگزین هم در دسترس نیست.</p>:
    r.source?<p>برآورد تقریبی با شاخص گروه صنفی از <bdi>{r.source}</bdi>، نه قیمت خود فروشگاه.</p>:
    <p>فروش دوره جاری به قیمت دوره قبل حدود {money(a.sales/r.price!)} است. سهم تغییر ترکیب در میانگین قیمت سبد مشترک {pct(r.mix)} است.</p>}
  <p className="muted">{faInt(r.matched)} کالای مشترک · حداقل پوشش {pct(r.coverage)} · شاخص فیشر با وزن مقدار فروش هر دو دوره، بعد از تخفیف و بدون مالیات و ارسال.</p>
  <p>میانگین فاکتور {a.orders?money(a.sales/a.orders):'—'} · میانه {money(a.median)} · سهم بزرگ‌ترین فاکتور {pct(a.sales>0?a.largest/a.sales:null)}</p>
  <p>{r.ordinary==null?'برای شناسایی سفارش‌های غیرعادی، حداقل ۲۰ فاکتور مثبت در هر دوره لازم است.':<>فاکتورهای استثنایی {faInt(a.special)} در برابر {faInt(b.special)} · فروش عادی از {money(b.ordinary)} به {money(a.ordinary)} رسید. تغییر اسمی بدون این فاکتورها {pct(r.ordinary)}. حد تشخیص این دوره {money(a.limit)} است. مبلغ باید از پنج برابر میانه و چارک سوم به‌علاوه سه برابر فاصله چارک‌ها بیشتر باشد.</>}</p>
  <p>فاکتور {faInt(a.orders)} در برابر {faInt(b.orders)} ({pct(r.orders)}) · تغییر تعداد اقلام مشترک {pct(r.units)} · روزهای دارای فروش {faInt(a.days)} در برابر {faInt(b.days)} · تغییر واقعی به‌ازای روز فروش {pct(r.daily)}</p>
  {r.physicalChange&&<p>برآورد از اندازه صریح در نام اقلام · {faDec(r.physicalChange.now)} {r.physicalChange.unit} در برابر {faDec(r.physicalChange.old)} · تغییر {pct(r.physicalChange.delta)}</p>}
  <p>خریدار شناسایی‌شده {faInt(a.buyers)} در برابر {faInt(b.buyers)} · تغییر {pct(r.buyers)} · خریدار با چند فاکتور {faInt(a.repeat)} در برابر {faInt(b.repeat)}{r.buyers==null?' · برای محاسبه تغییر، دست‌کم ۷۰٪ فاکتورهای هر دوره باید مشتری مشخص داشته باشند و اختلاف پوشش دو دوره حداکثر ۱۰ واحد درصد باشد و دوره قبل خریدار داشته باشد.':''}</p>
  <p>سود ثبت‌شده فروش {money(a.profit)} · سود با تأمین مجدد به بهای روز {a.restock==null?'نامشخص':money(a.restock)} · پوشش ردیف‌های دارای بهای جایگزینی در ۳۰ روز اخیر {pct(a.fresh)}. برای مقایسه، هزینه فعلی تأمین همان تعداد کالا جایگزین هزینه تاریخی شده است.</p>
  <p>حاشیه سود فروش {margin(a)} در برابر {margin(b)} · اختلاف سود به قیمت دوره قبل {r.profit==null?'نامشخص':money(r.profit)}. سود فقط با ثبت بهای خرید همه اقلام نمایش داده می‌شود. تعدیل با قیمت فروش، هزینه جایگزینی کالا را نمی‌سنجد.</p>
  {r.sameStore!=null&&<p>تغییر مبلغ اسمی شعب مشترک صندوق {pct(r.sameStore)} · فروش بدون شعبه در این عدد لحاظ نشده است.</p>}
  {r.changed&&<p>ترکیب شعب ثبت‌شده تغییر کرده است. مقایسه کل فروشگاه به‌تنهایی برای قضاوت درباره شعب قبلی کافی نیست.</p>}
  {!!r.lost.length&&<p>افت تعداد فروش اقلام مشترک · {r.lost.map(x=>[x.group,x.name].filter(Boolean).join(' / ')+' ('+faInt(-x.delta)+' کمتر)').join('، ')}</p>}
 </>;
}
async function Read({claims,mode,start}:Props){
 const day=analyticsAsOf();
 const begin=await start;
 const {prior:r,year:y,goal}=await withTenant(claims,async db=>({...await volume(db,day),goal:begin?await replacementGoal(db,begin,day):null}));
 if(!goal?.orders&&!r.a.orders&&!r.b.orders&&mode!=='detail')return null;
 const note=advice(r,y);
 return <details className="card card-body" id="growth-volume" open={mode==='detail'} style={{overflowWrap:'anywhere'}}>
 <summary><strong>{r.hidden?'افت پنهان فروش':r.real==null?'رشد واقعی هنوز مشخص نیست':'تغییر واقعی '+pct(r.real)}</strong> {(goal?.profit??r.a.restock??0)<0?' · هشدار زیان تأمین مجدد':''} · شش ماه کامل شمسی نسبت به شش ماه قبل{r.nominal!=null&&' · اسمی '+pct(r.nominal)}</summary>
 {goal&&goal.orders>0&&<p>از شروع دوره هدف تاکنون · {goal.profit==null?'برآورد سود با تأمین مجدد ممکن نیست. بهای معتبر برای '+faInt(goal.covered)+' از '+faInt(goal.orders)+' فاکتور ثبت شده است.':<>سود با بهای جایگزینی {money(goal.profit)} {goal.profit<0&&' · پیش از تخفیف، بهای خرید روز را بازبینی کنید.'}</>} <Link href="/pricing">بررسی بهای تأمین</Link></p>}
 <p><strong>{labels[r.level]}</strong> · {guidance[r.level]} {note}</p>
 {mode==='forecast'&&<p>در آموزش پیش‌بینی، سهم فاکتور استثنایی به سقف آماری ۱۳ هفته قبل محدود می‌شود. سوابق واقعی دست‌نخورده‌اند.</p>}
 {mode==='goal'&&<p>درصد تحقق هدف درآمدی بر پایه مبلغ ثبت‌شده است. برای بررسی رشد، تغییر واقعی و تعداد خرید را نیز بسنجید.</p>}
 {mode==='coach'&&<p>تغییر فروش کل به‌تنهایی اثر مربی را ثابت نمی‌کند. نتیجه اقدام را با دوره و گروه مقایسه خودش بسنجید.</p>}
 {mode==='forecast'&&<p>پیش‌بینی درآمد با قیمت جاری است. برای تعیین موجودی از پیش‌بینی تعداد و خطای همان پیش‌بینی استفاده کنید.</p>}
 {mode==='customers'&&<p>تعدیل مبالغ خرید مشتری {r.a.adjust?'روشن است. فقط بازه‌هایی با زنجیره پیوسته قیمت تعدیل می‌شوند.':'خاموش است. رتبه پولی مشتری بر مبنای مبلغ اسمی است.'} {claims.seller_role==='owner'&&<Link href="/settings#infl-h">تنظیمات تعدیل</Link>}</p>}
 <Comparison r={r}/>
 <details><summary>همین ماه‌ها در سال گذشته · تغییر واقعی {pct(y.real)}</summary><Comparison r={y}/></details>
 <p className="muted">روز فروش لزوماً روز باز بودن فروشگاه نیست. تعداد اقلام از فاکتور است. وزن یا حجم فقط در صورت ثبت اندازه روشن در نام همه کالاها برآورد می‌شود. تغییر بسته‌بندی باید با شناسه جداگانه ثبت شود.</p>
 {mode!=='decision'&&claims.seller_role==='owner'&&<Link href="/growth/diagnosis">بررسی همراه مربی</Link>}
 </details>;
}
export function RealGrowth(props:Props){
 if(!seesOwnerViews(props.claims))return null;
 return <Suspense fallback={null}><Read {...props}/></Suspense>;
}
