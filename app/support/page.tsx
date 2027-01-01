import {installed,context,people,plans} from '@/modules/support/reviews';
import {inquiryPage} from '@/modules/inquiries';
import Form from '../decisions/audience-form';
import {change} from '../decisions/actions';
import SolarDate from '../solar-date';
import deskStyle from './desk.module.css';
import {ShopRoads} from './shop-road';
import {road} from '@/modules/support/road';
import { Cases } from '../growth/handoff';
import { cases } from '@/modules/coaching/cases';
import {coachInbox} from '@/modules/coaching';
import {saveGrowth} from '../growth/actions';
import { permitted } from '@/lib/support-policy';
import Link from 'next/link';
import { redirect } from 'next/navigation';
import { getSessionClaims } from '@/lib/auth';
import { withTenant } from '@/lib/db';
import { analyticsAsOf, businessToday } from '@/lib/as-of';
import { toFaDigits } from '@/lib/digits.mjs';
import { faDate, faInt, faTomanCompact } from '@/lib/format';
import { claimsFor, mySupportStores, supportTasks, supportWeekSummary, type SupportTask } from '@/modules/support';
import { switchStoreAction, taskDoneAction, followupAction } from './actions';

import { readPortfolio, scoredStore, type PortfolioStore } from '@/modules/support/portfolio';
import { comparePortfolio, portfolioSignal } from '@/lib/support-priority.mjs';
import { StoreCard, StatTiles } from './portfolio/card';
import { PortfolioFilter } from './portfolio/filter';
import { Watch } from '../care/watch';

export const dynamic = 'force-dynamic';

/**
 * «میز مربی» (0187): every store of the signed-in supporter, with today's tasks (only when something calls for
 * them) and the week's, each with the numbers behind it; done with minutes and a note. Each store is read with that
 * store's own claims (the database checks the membership). Supporters only.
 */
export default async function SupportDesk({ searchParams }: { searchParams: Promise<{ done?: string;denied?:string;route?:string;review?:string; reviewed?:string }> }) {
  const claims = (await getSessionClaims('/support')) ?? redirect('/');
  if (claims.seller_role !== 'support') redirect('/');
  const { done, denied,route,review,reviewed } = await searchParams;
  const asOf = analyticsAsOf();
  const { stores, portfolio } = await withTenant(claims, async db => ({
    stores: await mySupportStores(db),
    portfolio: await readPortfolio(db,asOf),
  }));
  const desk: Awaited<ReturnType<typeof loadStore>>[]=[];
  // Bound concurrent connections even when a supporter has dozens of stores.
  async function loadStore(s: typeof stores[number]) {return withTenant(claimsFor(claims, s.seller_id), async (db) => {
    const access=(await db.query("SELECT to_jsonb(m)->'support_blocks' AS blocked,m.support_data FROM public.seller_members m WHERE m.user_id=$1 AND m.seller_id=$2 AND role='support' AND status='active'",[claims.sub,s.seller_id])).rows[0];
    const blocked:string[]=access?.blocked??[];
    if (!access) return null;
    const tasks=blocked.includes('tasks') ? {as_of:asOf,week:asOf,full:false,tasks:[] as SupportTask[]} : await supportTasks(db,asOf);
    tasks.tasks=tasks.tasks.filter(t=>!blocked.includes('tasks') && permitted(blocked,t.link)
      && !(t.key==='renewal' && blocked.includes('activation')) && !(t.key==='data_entry'&&!access?.support_data));
    const summary=portfolio?.find(p=>p.id===s.seller_id);
    if (summary?.tasksVisible && portfolioSignal(summary).behind && permitted(blocked,'/goal')) {
      const existing=(await db.query("SELECT done_at AS at,minutes,note,period::text FROM public.support_task_log WHERE seller_id=$1 AND task_key='revenue_attention' AND period=$2::date",[s.seller_id,asOf])).rows[0]??null;
      tasks.tasks.unshift({key:'revenue_attention',kind:'daily',priority:portfolioSignal(summary).priority===3?0:1,title:'عقب‌ماندگی هدف درآمد فروش',why:'مانده هدف '+faTomanCompact(portfolioSignal(summary).remaining)+'؛ سهم زمان '+faInt(summary.pace)+'٪، تحقق '+faInt(portfolioSignal(summary).progress)+'٪.',action:'نقشه جبران درآمد و پیشنهادهای کیمیاگر را بررسی کنید؛ اقدامات نیازمند تأیید را به مالک بسپارید.',link:'/goal',period:asOf,done:existing});
    }
    const ctx=access.support_data&&await installed(db)?await context(db):null;
    const queue=ctx?.decide?(await db.query(`select
      count(*) filter(where state='pending')::int n,count(*) filter(where state='consent')::int owners,
      extract(epoch from now()-min(modified) filter(where state='pending'))/3600 hours
      from public.coach_reviews where kind='plan' and seller_id=app.current_seller_id() and state in ('pending','consent')`)).rows[0]:null;
    const pending:number=queue?.n??0;
    const work=blocked.includes('tasks')?null:(await db.query(`select count(*)::int total,count(minutes)::int timed,sum(minutes)::int minutes
      from public.support_task_log where seller_id=app.current_seller_id() and done_by=app.current_user_id()
      and done_at>=app.day_start(app.week_start($1::date)) and done_at<app.day_start(app.week_start($1::date)+7)`,[asOf])).rows[0];
    const batch=pending && ctx && review===s.seller_id ? {ctx,pool:await people(db,businessToday()),rows:(await plans(db)).filter(r=>r.state==='pending')}:null;
    const assigned=access.support_data&&!blocked.includes('tasks')&&permitted(blocked,'/inquiries')?(await inquiryPage(db,'manual',1,true,true)).total:0;
    return {assigned,work,queue,pending,batch,route:await road(db,businessToday()),blocked,summary,shared:await cases(db,'agent'),questions:await coachInbox(db),
    store: s, tasks, week: blocked.includes('tasks') ? {week:asOf,tasks:0,minutes:0} : await supportWeekSummary(db, asOf),
    period: blocked.includes('tasks') || !permitted(blocked,'/service-review') ? null : (await db.query(`SELECT b.contract,t.* FROM public.service_review_period() b
      CROSS JOIN LATERAL (SELECT count(*) AS tasks, count(minutes) AS timed, sum(minutes) AS minutes FROM public.support_task_log
      WHERE done_at>=b.lo AND done_at<b.hi) t`)).rows[0],
  };});}
  for(let i=0;i<stores.length;i+=4) desk.push(...await Promise.all(stores.slice(i,i+4).map(loadStore)));
  const live=desk.filter((d):d is NonNullable<typeof d>=>d!==null);
  const summaries=live.flatMap(d=>d.summary?[{...scoredStore(d.summary,d.tasks.tasks.filter(t=>!t.done&&t.priority<=1).length),d}]:[]).sort(comparePortfolio);
  const attention=live.filter(d=>d.assigned||d.pending||d.questions?.length||Number(d.summary?.due)>0||d.tasks.tasks.some(t=>!t.done&&t.priority<=1)||(d.summary&&portfolioSignal(d.summary).priority>=2));
  const urgency=(d:typeof live[number])=>Math.max(d.summary?portfolioSignal(d.summary).priority:0,d.questions?.length||Number(d.summary?.due)>0?3:d.pending?2:1);
  attention.sort((a,b)=>urgency(b)-urgency(a)||Number(b.queue?.hours??0)-Number(a.queue?.hours??0)||b.pending-a.pending);
  const work=live.flatMap(d=>d.work?[d.work]:[]);
  const total=work.reduce((n,w)=>n+w.total,0), timed=work.reduce((n,w)=>n+w.timed,0);
  const rate = Number(process.env.SUPPORT_HOURLY_COST_TOMAN);
  const open = live.reduce((n, d) => n + d.tasks.tasks.filter((t) => !t.done).length, 0);

  return (
    <main className="shell portfolio-shell">
      <header className={deskStyle.head}>
        <div className={deskStyle.title}><h1>میز مربی</h1><Watch /></div>
        <div className={deskStyle.stats}>
          <div><b>{faInt(live.length)}</b> فروشگاه</div>
          <div><b>{faInt(open)}</b> کار باز</div>
          <div><b>{faInt(live.reduce((n,d)=>n+(d.questions?.length??0),0))}</b> پرسش مالک</div>
          {portfolio!==null&&<div><b>{faInt(summaries.reduce((n,s)=>n+Number(s.due??0),0))}</b> موعد پیگیری</div>}
        </div>
        {!!live.length&&<details><summary>زمان کار و انتظار تصمیم</summary>
          <p>این هفته در {faInt(work.length)} فروشگاه قابل مشاهده، زمان {faInt(timed)} از {faInt(total)} کار خودت ثبت شده است · {timed?faInt(work.reduce((n,w)=>n+Number(w.minutes),0))+' دقیقه':'زمان نامشخص'}</p>
          <p>زمان ثبت کارها با حضور در اپ و گزارش ماهانه جمع نمی‌شود. برنامه‌های منتظر تصمیم ممکن است جزو کارهای باز هم باشند.</p>
          {live.filter(d=>d.pending||d.queue?.owners).map(d=><p key={d.store.seller_id}>{d.store.name} · {d.summary?.followups.filter(f=>!f.completed_at).map(f=>f.due_date).sort().slice(0,1).map(day=><span key={day}>موعد پیگیری {faDate(day)} · </span>)}منتظر مربی {faInt(d.pending)} {d.pending>0&&'· قدیمی‌ترین انتظار حدود '+faInt(Math.max(0,Math.floor(+d.queue.hours)))+' ساعت'} · منتظر تأیید مالک {faInt(d.queue.owners)}</p>)}
        </details>}
        {!!live.length&&<form className={deskStyle.pick} action="/support/diagnosis">
          <label htmlFor="diagnosis-store">پرونده کسب‌وکار</label>
          <select id="diagnosis-store" name="store" defaultValue={live.find(d=>d.store.seller_id===route)?.store.seller_id??live.find(d=>d.store.current)?.store.seller_id??live[0].store.seller_id}>
            {live.map(d=><option key={d.store.seller_id} value={d.store.seller_id}>{d.store.name}</option>)}
          </select>
          <button type="submit" className="btn btn-primary">مشاهده پرونده و ثبت تحلیل</button>
          <button type="submit" className="btn" formAction="/decisions">بررسی و تأیید پیشنهادها</button>
        </form>}
      </header>
      <section className="card card-body" id="triage">
        <h2>نیازمند رسیدگی · {faInt(attention.length)} فروشگاه</h2>
        {reviewed==='yes'&&<p role="status">تصمیم ثبت شد.</p>}
        {!attention.length&&<p>مورد فوری یا پیشنهادی برای بررسی ندارید.</p>}
        {attention.map(d=><div className="agile-row" key={d.store.seller_id}>
          <strong>{d.store.name} · {urgency(d)>=3?'فوری':'پیگیری'}</strong>
          {!!d.assigned&&<form action={switchStoreAction}><input type="hidden" name="seller" value={d.store.seller_id}/><input type="hidden" name="mine" value="1"/><button className="btn" name="destination" value="/inquiries">پیگیری‌های من · {faInt(d.assigned)}</button></form>}
          {!!d.pending&&<a className="btn" href={'/support?review='+d.store.seller_id+'#queue'}>بررسی {faInt(d.pending)} برنامه</a>}
          {!!d.questions?.length&&<a href="#questions">پاسخ به مالک</a>}
          <a href={'/support?route='+d.store.seller_id+'#roads'}>{Number(d.summary?.due)>0?'موعد پیگیری':d.tasks.tasks.filter(t=>!t.done).sort((a,b)=>a.priority-b.priority)[0]?.title||'مرور پرونده'}</a>
        </div>)}
        {live.map(({store,batch})=>batch&&<div id="queue" key={store.seller_id}>
          <h2>تصمیم مربی · {store.name}</h2>
          {batch.rows.map(r=><details key={r.id+'-'+r.version} className="home-more">
            <summary>{r.body.action} · {faDate(r.body.start)}</summary>
            <p>{r.body.issue} · {r.body.reason}</p>
            {r.body.profile!==batch.ctx.stamp?<a href={'/decisions?store='+store.seller_id+'#r-'+r.id}>شناسنامه تغییر کرده است. بازبینی برنامه</a>:
            <form action={change.bind(null,{actor:claims.sub,store:store.seller_id,kind:'plan',stamp:batch.ctx.stamp,id:r.id,version:r.version,desk:true})}>
              <Form store={store.seller_id} b={r.body} p={batch.ctx.profile} pool={batch.pool} day={businessToday()} review edit/>
            </form>}
          </details>)}
          <a href={'/decisions?store='+store.seller_id}>همه پیشنهادها و سوابق</a>
        </div>)}
      </section>
      <details id="roads" open={!!route}><summary>مسیر رشد و کارهای فروشگاه‌ها</summary>
      <ShopRoads selected={route} rows={live.flatMap(d=>d.route?[{id:d.store.seller_id,name:d.store.name,r:d.route}]:[])}/>
      </details>
      <div id="coach-cases">{live.map(d=><Cases key={d.store.seller_id} store={d.store} rows={d.shared}/>)}</div>
      {live.some(d=>d.questions?.length)&&<section id="questions" className="card card-body"><h2>پرسش‌های رشد · {faInt(live.reduce((n,d)=>n+(d.questions?.length??0),0))} پرسش باز</h2>
        {live.map(d=>d.questions?.map(q=><form key={q.id} action={saveGrowth} className="card card-body">
         <strong>{d.store.name} · {faDate(q.sent)}</strong><p style={{overflowWrap:'anywhere'}}>{q.question}</p>
         <input type="hidden" name="store" value={d.store.seller_id}/><input type="hidden" name="op" value="reply"/><input type="hidden" name="id" value={q.id}/>
         <label>پاسخ به مالک<textarea name="text" maxLength={600} minLength={3} required/></label><button className="btn btn-primary">ارسال پاسخ</button>
        </form>))}
      </section>}
      {denied && <p role="alert" className="notice">مالک فروشگاه دسترسی به این بخش یا یکی از اطلاعات مورد نیاز آن را بسته است.</p>}
      {done && <p className="notice" role="status">ثبت شد.</p>}
      {live.length === 0 && <p className="notice">هنوز مربی هیچ فروشگاهی نیستید. مدیر اپ یا سرپرست باید کسب‌وکار را به شما تخصیص دهد.</p>}
      {portfolio===null&&<p className="notice">برای فعال شدن داشبورد جامع و یادآوری‌ها، Migration جدید را نصب کنید. امکانات قبلی در دسترس هستند.</p>}
      {portfolio!==null&&<>
        <details><summary>گزارش تفصیلی فروشگاه‌ها و اشتراک‌ها</summary><h2>هشدارهای عملکرد و اشتراک · {faInt(summaries.filter(s=>s.signal.priority>=2||s.d.questions?.length).length)} فروشگاه</h2>
        <details><summary>وضعیت همه فروشگاه‌ها</summary><StatTiles items={[
          ['نیازمند اقدام فوری',summaries.filter(s=>s.signal.priority===3).length],['کارهای امروز من',summaries.reduce((n,s)=>n+Number(s.agents[0]?.todayDone??0),0)],['اشتراک رو به پایان',summaries.filter(s=>s.signal.renewal).length]
        ]}/>
        <p className="muted">اولویت بر مبنای هشدار واقعی، فاصله از مسیر درآمد، پیگیری و اشتراک است؛ رشد ناشی از اقدام تضمین یا برآورد نشده است. اطلاعات محدودشده توسط مالک در محاسبات لحاظ نمی‌شود.</p>
        </details><PortfolioFilter exceptions entries={summaries.map(s=>({id:s.id,name:s.name,search:s.name,priority:s.d.questions?.length?3:s.signal.priority,behind:s.signal.behind,renewal:s.signal.renewal,noAgent:false,supervisors:[],card:<StoreCard s={s} open={s.d.tasks.tasks.filter(t=>!t.done).length}>
          {s.signal.priority>=2&&<p><strong>گام راهبری · </strong>{s.signal.reasons.some(r=>r.key==='case')?'اول وضعیت پرونده باز را روشن کن.':s.signal.reasons.some(r=>r.key==='due')?'نتیجه قول قبلی را از مالک بپرس.':s.signal.behind?'مانع فروش را از مالک بپرس و فقط یک اقدام با موعد مشخص توافق کن.':s.signal.renewal?'با مالک وضعیت ادامه همکاری را روشن کن.':'کار فوری را با مالک مرور کن.'}</p>}
          {live.length===1||route===s.id?<TypeLink d={s.d}/>:<a href={'/support?route='+s.id+'#roads'}>جزئیات پرونده</a>}
          <form action={switchStoreAction} className="inline-form"><input type="hidden" name="seller" value={s.id}/><button className="btn btn-primary">ورود به کسب‌وکار</button>{s.signal.behind&&permitted(s.d.blocked,'/goal')&&<button className="btn" name="destination" value="/goal">نقشه جبران درآمد</button>}</form>
          {s.d.tasks.tasks.some(t=>!t.done)&&<div className="portfolio-next"><strong>موضوع گفتگو با مالک</strong><p>{[...s.d.tasks.tasks].filter(t=>!t.done).sort((a,b)=>a.priority-b.priority)[0].action}</p></div>}
          <details><summary>اقدامات و پیگیری‌های فروشگاه</summary><StoreTasks d={s.d} rate={rate}/></details>
          {s.tasksVisible&&<Followups s={s}/>}
        </StoreCard>}))}/></details>
      </>}
      {portfolio===null&&live.map(d=><section key={d.store.seller_id} id={'s-'+d.store.seller_id} className="card card-body"><h2>{d.store.name}</h2><TypeLink d={d}/><form action={switchStoreAction}><input type="hidden" name="seller" value={d.store.seller_id}/><button className="btn">ورود به فروشگاه</button></form><StoreTasks d={d} rate={rate}/></section>)}
    </main>
  );
}

type StoreDetail = {store: {seller_id:string;name:string;current:boolean};tasks: import('@/modules/support').SupportTasks;week:{week:string;tasks:number;minutes:number};period:{contract?:unknown;timed?:unknown;tasks?:unknown;minutes?:unknown}|null;blocked:string[]};
function StoreTasks({d,rate}:{d:StoreDetail;rate:number}) {
 const {store,tasks,week,period,blocked}=d;
 const daily=tasks.tasks.filter(t=>t.kind==='daily'), weekly=tasks.tasks.filter(t=>t.kind==='weekly');
 return <>            {blocked.includes('tasks')?<p>دسترسی به کارهای این فروشگاه بسته است.</p>:<>
            <p className="muted">این هفته: {faInt(week.tasks)} کار انجام شد، {faInt(week.minutes)} دقیقه (همه اعضای فروشگاه).</p>
            {period&&<p>{period?.contract ? 'دوره قرارداد' : '۹۰ روز اخیر'}: زمان {faInt(Number(period?.timed))} از {faInt(Number(period?.tasks))} کار ثبت شد. هزینه زمان ثبت‌شده: {Number.isFinite(rate) && rate > 0 && period?.minutes != null ? faInt(Math.round(Number(period?.minutes) * rate / 60)) + ' تومان' : 'برای محاسبه به زمان ثبت‌شده و نرخ ساعتی مربی نیاز است'}.</p>}
            <h3 style={{ marginBlock: 8 }}>امروز</h3>
            {daily.length === 0 ? <p className="muted">امروز کار فوری‌ای نیست.</p> : daily.map((t) => <Task key={t.key} t={t} seller={store.seller_id} current={store.current} />)}
            <h3 style={{ marginBlock: 8 }}>این هفته (از {faDate(tasks.week)})</h3>
            {weekly.map((t) => <Task key={t.key} t={t} seller={store.seller_id} current={store.current} />)}
            </>}
</>;
}
function Followups({s}:{s:PortfolioStore}) {
 return <details open={Number(s.due)>0}><summary>یادآوری پیگیری بعدی و نتیجه</summary>
 <form action={followupAction} className="portfolio-form"><input type="hidden" name="seller" value={s.id}/><input type="hidden" name="op" value="add"/><label>تاریخ پیگیری<SolarDate name="due" min={businessToday()} defaultValue={businessToday()} required/></label><label>موضوع پیگیری<textarea name="note" minLength={3} maxLength={500} required placeholder="مثلاً تماس درباره اجرای پیشنهاد فروش"/></label><button className="btn">ثبت یادآوری</button></form>
 {s.followups.map(f=><div key={f.id} className="portfolio-agent"><strong>{faDate(f.due_date)} · {f.completed_at?'انجام شد':f.due_date<=businessToday()?'سررسید شده':'باز'}</strong><p>{f.note}</p>{f.completed_at?<p>نتیجه: {f.result}</p>:<form action={followupAction} className="portfolio-form"><input type="hidden" name="seller" value={s.id}/><input type="hidden" name="op" value="complete"/><input type="hidden" name="id" value={f.id}/><label>نتیجه واقعی پیگیری<input name="note" minLength={3} maxLength={500} required/></label><button className="btn">ثبت نتیجه و بستن</button></form>}</div>)}
 <small className="muted">تا ۵۰ پیگیری آخر؛ شمار پیگیری باز شامل همه موارد است.</small></details>;
}

function Task({ t, seller, current }: { t: SupportTask; seller: string; current: boolean }) {
  return (
    <div className="card" style={{ marginBlockEnd: 8 }}><div className="card-body" style={{ display: 'grid', gap: 6 }}>
      <div className="inline-form">
        <strong>{t.title}</strong>
        {t.done ? <span className="badge success">انجام شد{t.done.minutes != null ? ` · ${faInt(t.done.minutes)} دقیقه` : ''}</span>
          : t.priority === 1 ? <span className="badge warning">مهم</span> : null}
      </div>
      <p style={{ margin: 0 }}>{toFaDigits(t.why)}</p>
      <p className="muted" style={{ margin: 0 }}>{t.action}{current && <> · <Link href={t.link}>رفتن به صفحه</Link></>}</p>
      {t.done?.note && <p className="muted" style={{ margin: 0 }}>یادداشت: {t.done.note}</p>}
      {!t.done && (
        <form action={taskDoneAction} className="inline-form">
          <input type="hidden" name="seller" value={seller} />
          <input type="hidden" name="key" value={t.key} />
          <input type="hidden" name="period" value={t.period} />
          <input name="minutes" inputMode="numeric" placeholder="دقیقه" aria-label="چند دقیقه طول کشید" style={{ inlineSize: 80, flex: 'none' }} />
          <input name="note" maxLength={500} placeholder="یادداشت کوتاه (اختیاری)" aria-label="یادداشت" />
          <button type="submit" className="btn">انجام شد</button>
        </form>
      )}
    </div></div>
  );
}

function TypeLink({d}:{d:{store:{seller_id:string};blocked:string[]}}){
 if(['settings','marketing','customers','goal','tasks','assistant','reports','finance','sales'].some(k=>d.blocked.includes(k)))return null;
 return <Link href={`/support/classify?store=${d.store.seller_id}`}>نوع کسب‌وکار و الگوی خرید بر اساس فروش</Link>
}
