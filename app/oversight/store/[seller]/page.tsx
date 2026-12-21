import Link from 'next/link';
import {redirect} from 'next/navigation';
import type {PoolClient} from 'pg';
import type {ReactNode} from 'react';
import {getSessionClaims} from '@/lib/auth';
import {withTenant,withMonitorRead} from '@/lib/db';
import {analyticsAsOf} from '@/lib/as-of';
import {faDate,faDateTime,faDec,faInt,faPct,faTomanCompact as money} from '@/lib/format';
import {getSalesSummary} from '@/modules/profitability';
import {getActiveGoal} from '@/modules/goals';
import {getCustomerOverview} from '@/modules/customer-intelligence';
import {getInventoryIntelligence,SIGNAL_META} from '@/modules/inventory';
import {getBasketRules} from '@/modules/recommender';
import {getOpenSuggestions,getSuggestionSummary,getOutcomeSummary} from '@/modules/suggestions';
import {getOpenInsights,explain} from '@/modules/insights';
import {getCampaigns} from '@/modules/action-engine';
import {getLatestForecast,METHOD_FA,getReorderPoints} from '@/modules/forecast';
import {getProfitLoss,getTrialBalance} from '@/modules/accounting';
import {getAlerts,ALERT_FA,RECOMMENDATION_FA} from '@/modules/competitors';
import {getDataQuality,getDataFreshness} from '@/modules/ingestion';
import {UUID} from '@/modules/monitor/visits';
import {openStoreMonitor,closeStoreMonitor} from '../actions';
import {StatTiles} from '../../../support/portfolio/card';
export const dynamic='force-dynamic';

const TABS=[
 ['today','امروز و اهداف'],['sales','فروش و سود'],['books','حسابداری'],['customers','هوش مشتری'],['stock','کالا و موجودی'],
 ['forecast','تقاضا و رقبا'],['actions','پیشنهادها و کمپین‌ها'],['service','پشتیبانی و کیفیت داده']
] as const;
type Tab=typeof TABS[number][0];
const segment:Record<string,string>={VIP:'ویژه',Opportunity:'فرصت رشد',New:'جدید','At Risk':'احتمال از دست رفتن',Churned:'مدت زیادی است خرید نکرده',Regular:'عادی',Dormant:'غیرفعال',Others:'سایر'};
const status:Record<string,string>={draft:'پیش‌نویس',pending_approval:'منتظر تأیید مالک',approved:'تأییدشده',scheduled:'زمان‌بندی‌شده',executed:'اجراشده',expired:'منقضی',cancelled:'لغوشده',rejected:'ردشده',running:'در جریان',measured:'سنجیده‌شده',completed:'پایان‌یافته'};
function Table({headers,rows,empty='داده‌ای برای نمایش نیست.'}:{headers:string[];rows:ReactNode[][];empty?:string}) {
 return rows.length?<div className="table-wrap"><table className="table-stack"><thead><tr>{headers.map((h,i)=><th key={i}>{h}</th>)}</tr></thead>
 <tbody>{rows.map((r,i)=><tr key={i}>{r.map((v,j)=><td key={j} data-label={headers[j]}>{v}</td>)}</tr>)}</tbody></table></div>:<p className="muted">{empty}</p>;
}
function Section({title,children}:{title:string;children:ReactNode}){return <section className="card card-body"><h2>{title}</h2>{children}</section>}
const fresh=(s:{kind:string;asOf?:string})=>s.kind==='snapshot'?'آخرین تحلیل ذخیره‌شده: '+faDate(s.asOf):'محاسبه زنده';
async function tabContent(db:PoolClient,tab:Tab,asOf:string):Promise<ReactNode> {
 if(tab==='today'){
  const g=await getActiveGoal(db,asOf);
  const s=await getSalesSummary(db,asOf,7);
  const target=g.revenue.target, ratio=target!==null&&target>0?g.revenue.actual/target:null;
  return <>
   <Section title="هدف فعال درآمد و سود">
    <p>{g.name} · {faDate(g.month_start)} تا {faDate(g.month_end)}</p>
    <StatTiles items={[[ 'هدف درآمد',money(target)],['درآمد ثبت‌شده',money(g.revenue.actual)],['تحقق درآمد',faPct(ratio)],['روزهای باقی‌مانده',g.days_left],['هدف سود',money(g.goal?.target)],['سود ثبت‌شده',money(g.profit_so_far)]]}/>
    {ratio===null?<p className="muted">هدف درآمد هنوز تعریف نشده است.</p>:<><div className="portfolio-progress" role="progressbar" aria-label="تحقق هدف درآمد" aria-valuenow={Math.round(Math.max(0,Math.min(100,ratio*100)))} aria-valuemin={0} aria-valuemax={100}><span style={{inlineSize:Math.max(0,Math.min(100,ratio*100))+'%'}}/></div><p>سهم زمان: {faDec(g.time_pct)}٪ · مانده درآمد: {money(Math.max(0,Number(target)-g.revenue.actual))}</p></>}
    <p className="muted">هدف و شواهد از همان تحلیل هدف کسب‌وکار خوانده می‌شوند؛ هیچ هدفی از این نما تغییر نمی‌کند.</p>
   </Section>
   <Section title="فروش ۷ روز کامل گذشته"><StatTiles items={[['درآمد',money(s.current.revenue)],['سود حاصل از فروش',money(s.current.net_profit)],['تعداد فاکتور',s.current.orders],['درآمد هفته قبل',money(s.previous.revenue)]]}/></Section>
   <Section title="مسیر و فرصت‌های جبران هدف"><p>فرصت برآوردشده با ابزارهای کیمیا: {money(g.proposal.potential_total??g.proposal.levers_total)}</p>
     <p className="muted">برآوردها تضمین نتیجه نیستند؛ برای شواهد پیشنهادهای اجرایی به تب مربوط مراجعه کنید.</p>
   </Section></>;
 }
 if(tab==='sales'){
  const s=await getSalesSummary(db,asOf,30);
  return <>
   <Section title="۳۰ روز کامل گذشته"><StatTiles items={[['درآمد',money(s.current.revenue)],['سود حاصل از فروش',money(s.current.net_profit)],['فاکتور',s.current.orders],['میانگین سبد',money(s.current.aov)],['تخفیف',money(s.current.discount_cost)],['درآمد دوره قبل',money(s.previous.revenue)]]}/>
    <p className="muted">سود حاصل از فاکتور طبق تعریف گزارش فروش است؛ سود حسابداری پس از همه هزینه‌های ثابت نیست.</p></Section>
   <Section title="روند روزانه"><Table headers={['روز','درآمد','سود حاصل از فروش','فاکتور']} rows={s.daily.map(d=>[faDate(d.day),money(d.revenue),money(d.net_profit),faInt(d.orders)])}/></Section>
   <Section title="فروش دسته‌های کالا"><Table headers={['دسته','درآمد','سود']} rows={(s.top_categories??[]).map(d=>[d.category,money(d.revenue),money(d.net_profit)])}/></Section>
  </>;
 }
 if(tab==='books'){
  const start=new Date(Date.parse(asOf+'T12:00:00Z')-30*86400000).toISOString().slice(0,10);
  const end=new Date(Date.parse(asOf+'T12:00:00Z')-86400000).toISOString().slice(0,10);
  const ledger=await getProfitLoss(db,start,end);
  const trial=await getTrialBalance(db,end);
  return <><Section title="صورت سود و زیان ثبت‌شده در دفاتر"><p className="muted">{faDate(start)} تا {faDate(end)} · فقط اسناد حسابداری ثبت‌شده</p>
   <StatTiles items={[[ 'درآمد دفاتر',money(ledger.total_income)],['بهای فروش',money(ledger.cost_of_sales)],['سود ناخالص',money(ledger.gross_profit)],['هزینه‌ها',money(ledger.total_expenses)],['سود خالص دفاتر',money(ledger.net_profit)]]}/>
   <Table headers={['درآمد یا هزینه','مبلغ']} rows={[...ledger.income,...ledger.expenses].map(x=>[x.name,money(x.amount)])}/></Section>
   <Section title="تراز آزمایشی"><Table headers={['حساب','بدهکار','بستانکار','مانده']} rows={trial.map(x=>[x.name,money(x.debit),money(x.credit),money(x.balance)])}/></Section></>;
 }
 if(tab==='customers'){
  const c=await getCustomerOverview(db,asOf,null,false);
  const b=await getBasketRules(db,asOf);
  return <><Section title="تحلیل رفتار مشتریان"><p className="muted">{fresh(c.source)} · {faInt(c.total)} مشتری در تحلیل</p>
   <Table headers={['گروه','تعداد','ارزش خرید','سود','دارای مجوز بازاریابی']} rows={c.segments.map(x=>[segment[x.segment]??x.segment,faInt(x.customers),money(x.monetary),money(x.netProfit),faInt(x.contactable)])}/>
   </Section><Section title="سبد خرید — ۳۰ قاعده فعال برتر"><Table headers={['کالا','کالای همراه','اطمینان','Lift']} rows={b.slice(0,30).map(x=>[x.antecedentName,x.consequentName,faPct(x.confidence),faDec(x.lift)])}/></Section></>;
 }
 if(tab==='stock'){
  const x=await getInventoryIntelligence(db,asOf);
  const order=['restock','dead_stock','low_velocity','healthy'];
  const ranked=[...x.rows].sort((a,b)=>order.indexOf(a.signal)-order.indexOf(b.signal)||a.sku.localeCompare(b.sku));
  return <Section title="هوش کالا و موجودی"><p className="muted">{fresh(x.source)} · {faInt(x.rows.length)} کالا. حداکثر ۱۰۰ مورد بر اساس اولویت هشدار.</p>
    <StatTiles items={order.map(k=>[SIGNAL_META[k as keyof typeof SIGNAL_META].label,x.rows.filter(r=>r.signal===k).length])}/>
    <Table headers={['کالا','موجودی','فروش در پنجره تحلیل','روز پوشش','وضعیت']} rows={ranked.slice(0,100).map(r=>[r.name,faInt(r.onHand),faInt(r.unitsSoldWindow),faDec(r.daysOfCover),SIGNAL_META[r.signal]?.label??r.signal])}/></Section>;
 }
 if(tab==='forecast'){
  const f=await getLatestForecast(db,asOf,'seller');
  const r=await getReorderPoints(db);
  const a=await getAlerts(db,asOf);
  return <><Section title="پیش‌بینی درآمد"><p>{f?('تاریخ محاسبه: '+faDate(f.as_of)):'هنوز پیش‌بینی ثبت نشده است.'}</p>
   <Table headers={['هفته','پیش‌بینی','بازه پایین','بازه بالا','روش']} rows={(f?.forecasts??[]).filter(x=>x.metric==='revenue').map(x=>[faDate(x.week_start),money(x.yhat),money(x.lo),money(x.hi),METHOD_FA[x.method]??x.method])}/></Section>
   <Section title="پیشنهاد سفارش"><Table headers={['کالا','موجودی','نقطه سفارش','مقدار پیشنهاد','تاریخ تحلیل']} rows={r.slice(0,50).map(x=>[x.product_name,faInt(x.on_hand),faInt(x.reorder_point),faInt(x.order_qty),faDate(x.as_of)])}/></Section>
   <Section title="هوش بازار و رقبا"><p>{faInt(a.length)} ردیف تحلیل رقبا · حداکثر ۵۰ مورد</p><Table headers={['کالا','رقیب','قیمت ما','قیمت رقیب','هشدار','پیشنهاد']} rows={a.slice(0,50).map(x=>[x.product_name,x.competitor_name,money(x.our_price),money(x.competitor_price),ALERT_FA[x.alert]??x.alert,RECOMMENDATION_FA[x.recommendation]??x.recommendation])}/></Section></>;
 }
 if(tab==='actions'){
  const s=await getOpenSuggestions(db);
  const summary=await getSuggestionSummary(db);
  const o=await getOutcomeSummary(db);
  const insights=await getOpenInsights(db);
  const campaigns=await getCampaigns(db);
  return <>
   <Section title="وضعیت پیشنهادهای کیمیا"><StatTiles items={['pending_approval','executed','rejected'].map(k=>[status[k],summary.filter(x=>x.status===k).reduce((a,b)=>a+b.n,0)])}/>
    <p>در ۳۰ روز گذشته، {faInt(o.treated)} نمونه پیشنهاد اجراشده و {faInt(o.control)} نمونه گروه مقایسه سنجیده شده‌اند.</p>
    {s.length===0?<p className="muted">پیشنهاد بازی وجود ندارد.</p>:s.map(x=><details key={x.id}><summary>{x.title} · {status[x.status]??x.status}</summary><p>{x.description}</p><p>سود اضافه مورد انتظار: {money(x.expectedNetProfit)} (برآورد)</p></details>)}</Section>
   <Section title="یافته‌های تحلیلی">{insights.length?insights.slice(0,50).map(i=>{const e=explain(i);return <details key={i.id}><summary>{e.title}</summary><p>{e.data}</p><p>{e.analysis}</p><p>{e.action} · {e.value}</p></details>}):<p>یافتهٔ باز ثبت نشده است.</p>}</Section>
   <Section title="کمپین‌ها"><Table headers={['نام','وضعیت','تحویل‌شده','ناموفق']} rows={campaigns.slice(0,100).map(c=>[c.name,status[c.status]??c.status,faInt(c.logs.delivered),faInt(c.logs.failed)])}/></Section>
  </>;
 }
 const q=await getDataQuality(db);
 const f=await getDataFreshness(db);
 const service=(await db.query('SELECT public.kimia_monitor_service() AS d')).rows[0].d as {
  events:{seq:number;actor:string|null;name:string;role:string;action:string;entity:string;at:string}[];
  tasks:{id:string;task_key:string;name:string;done_at:string;minutes:number|null;note:string|null}[];
  coach:{open:number;answered:number}
 };
 return <><Section title="کیفیت و تازگی داده"><StatTiles items={[[ 'کالای بدون بهای خرید',q.products_without_cost],['فاکتور ناسازگار',q.invoices_total_mismatch],['خطای ورود داده',q.open_import_errors],['آخرین فروش',faDateTime(f.last_invoice)],['آخرین ورود داده',faDateTime(f.last_import)],['آخرین تحلیل مشتری',faDateTime(f.last_analytics)]]}/></Section>
 <Section title="پشتیبانی و کوچینگ"><p>پرسش‌های اشتراکی مالک: {faInt(service.coach.open)} باز، {faInt(service.coach.answered)} پاسخ‌داده‌شده. دفترچه خصوصی مالک و متن پرسش‌ها در این نما افشا نمی‌شوند.</p>
  <Table headers={['پشتیبان','اقدام','زمان ثبت','دقیقه','نتیجه']} rows={service.tasks.map(t=>[t.name,t.task_key,faDateTime(t.done_at),faInt(t.minutes),t.note??'—'])}/></Section>
 <Section title="آخرین عملیات ثبت‌شده در حسابرسی"><Table headers={['عامل','نقش','عملیات','موضوع','زمان']} rows={service.events.map(e=>[e.name,e.role,e.action,e.entity,faDateTime(e.at)])}/><p className="muted">۵۰ رخداد اخیر از ثبت حسابرسی موجود؛ محتویات حساس قبل و بعد تغییر نمایش داده نمی‌شود.</p></Section></>;
}
export default async function MonitorStorePage({params,searchParams}:{params:Promise<{seller:string}>;searchParams:Promise<{visit?:string;tab?:string}>}){
 const claims=await getSessionClaims('/oversight');
 if(!claims?.kimia_team||!claims.session_family)redirect('/oversight');
 const {seller}=await params;
 const sp=await searchParams,visit=sp.visit??'',tab=TABS.find(x=>x[0]===sp.tab)?.[0]??'today';
 if(!UUID.test(seller)||!UUID.test(visit))redirect('/oversight');
 const directory=await withTenant(claims,async db=>{
   const level=(await db.query('SELECT public.support_role_live() AS role')).rows[0].role as string;
   if(!['admin','lead'].includes(level))return null;
   const board=(await db.query('SELECT public.kimia_team_board() AS d')).rows[0].d;
   return {level,stores:(board.stores??[]) as {id:string;name:string}[]};
 });
 if(!directory)redirect('/oversight');
 const store=directory.stores.find(s=>s.id===seller);
 if(!store)redirect('/oversight');
 const asOf=analyticsAsOf();
 let content:ReactNode;
 let authorized=false;
 try {
   // Authorization and each analysis share the same transaction. No owner effective role.
   content=await withMonitorRead(claims,seller,visit,async db=>{authorized=true;return tabContent(db,tab,asOf)});
 } catch(e) {
   console.error('monitor read failed', (e as {code?:string}).code??'error');
   content=<p role="alert" className="notice danger-notice">خواندن این بخش کامل نشد. داده را با صفر جایگزین نمی‌کنیم؛ دوباره تلاش کنید یا خطای سرور را بررسی کنید.</p>;
 }
 if(!authorized)redirect('/oversight');
 const base='/oversight/store/'+seller+'?visit='+visit;
 return <main className="shell monitor-workspace">
  <header className="kimia-context monitor-context">
   <div><h1>{store.name}</h1><p>شما در جایگاه {directory.level==='admin'?'مدیر اپ':'سرپرست پشتیبانی'} هستید · فقط مشاهده · تحلیل تا {faDate(asOf)}</p></div>
   <form action={openStoreMonitor} className="portfolio-switch"><label htmlFor="monitor-store">تغییر کسب‌وکار</label><select name="seller" id="monitor-store" required defaultValue={seller}>{directory.stores.map(s=><option key={s.id} value={s.id}>{s.name}</option>)}</select><button className="btn btn-primary">ورود</button></form>
   <form action={closeStoreMonitor}><button className="btn">بازگشت به میز کار</button></form>
   <form action="/api/logout" method="post"><button className="btn">خروج از حساب</button></form>
  </header>
  <nav aria-label="بخش‌های کسب‌وکار" className="monitor-tabs">{TABS.map(([k,label])=><Link key={k} href={base+'&tab='+k} prefetch={false} aria-current={tab===k?'page':undefined} className={'btn '+(tab===k?'btn-primary':'')}>{label}</Link>)}</nav>
  {content}
 </main>;
}
