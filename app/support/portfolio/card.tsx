import type { ReactNode } from 'react';
import {faInt,faDate,faDateTime,faTomanCompact} from '@/lib/format';
import {scoredStore} from '@/modules/support/portfolio';
export type Scored = ReturnType<typeof scoredStore>;
export function StatTiles({items}:{items:[string,number|string][]}) {return <div className="portfolio-stats">{items.map(([label,n])=><div className="card card-body" key={label}><small>{label}</small><strong>{typeof n==='number'?faInt(n):n}</strong></div>)}</div>}
export function StoreCard({s,children,monitor=false,open}:{s:Scored;children?:ReactNode;monitor?:boolean;open?:number}) {
 const {signal}=s;
 const pct=signal.progress;
 const label=['بدون هشدار فعلی','نیاز به بررسی','نیازمند اقدام','فوری'][signal.priority];
 return <article id={'s-'+s.id} className="card card-body portfolio-card" data-priority={signal.priority}>
 <header className="inline-form"><h3>{s.name}</h3><span className={'badge '+(signal.priority===3?'danger':signal.priority===2?'warning':'neutral')}>{label}</span>{s.current&&<span className="badge success">فعال</span>}</header>
 {s.goalVisible?<>{pct===null?<p className="muted">هدف درآمد فعال تعریف نشده است.</p>:<>
 <div className="inline-form"><strong>تحقق هدف درآمد {faInt(s.horizon)} ماهه: {faInt(pct)}٪</strong></div>
 <div className="portfolio-progress" role="progressbar" aria-label="تحقق درآمد" aria-valuenow={Math.round(Math.max(0,Math.min(100,pct)))} aria-valuemin={0} aria-valuemax={100}><span style={{inlineSize:Math.max(0,Math.min(100,pct))+'%'}} /></div>
 <p>فروش ثبت‌شده {faTomanCompact(s.actual)} از {faTomanCompact(s.target)} · مانده {faTomanCompact(signal.remaining)}</p>
 {signal.remaining!=null&&signal.remaining>0&&s.remainingDays!=null&&s.remainingDays>0&&<small>میانگین فروش لازم برای جبران مانده در روزهای باقی‌مانده: {faTomanCompact(signal.remaining/s.remainingDays)} در روز (محاسبه حسابی، نه پیش‌بینی).</small>}
 <small>سهم زمان {faInt(s.pace)}٪ · پایان {faDate(s.end)} · {faInt(s.remainingDays)} روز مانده</small>
 </>}</>:<p className="muted">دسترسی به شاخص‌های درآمد محدود است.</p>}
 <div className="portfolio-metrics">
 {open!=null&&<div><small>کار باز</small><strong>{faInt(open)}</strong></div>}
 {s.billingVisible&&<div><small>مانده اشتراک</small><strong>{s.subscriptionDays==null?'تعریف نشده':s.subscriptionDays<0?'پایان یافته':faInt(s.subscriptionDays)+' روز'}</strong></div>}
 {s.tasksVisible&&<div><small>پیگیری باز / سررسید</small><strong>{faInt(s.followupCount)} / {faInt(s.due)}</strong></div>}
 {monitor&&<div><small>پرونده باز</small><strong>{faInt(s.openCases)}</strong></div>}
 {s.pending!=null&&<div><small>پیشنهاد منتظر مالک</small><strong>{faInt(s.pending)}</strong></div>}
 {s.executed!=null&&<div><small>پیشنهاد اجراشده (۳۰ روز)</small><strong>{faInt(s.executed)}</strong></div>}
 </div>
 {signal.reasons.length>0&&<div className="portfolio-next"><strong>علت اولویت</strong><ul>{signal.reasons.map(r=><li key={r.key}>{r.text}</li>)}</ul></div>}
 {s.goalVisible&&s.recent!=null&&<p className="muted">فروش ۷ روز کامل گذشته: {faTomanCompact(s.recent)}{Number(s.prior)>0?' · تغییر نسبت به هفته قبل '+faInt((s.recent-Number(s.prior))*100/Number(s.prior))+'٪':''}</p>}
 {s.tasksVisible&&<p className="muted">آخرین پیگیری ثبت‌شده: {faDateTime(s.lastFollowup??s.agents.map(a=>a.last).filter((x):x is string=>!!x).sort().at(-1))}</p>}
 {monitor&&<details><summary>پشتیبان‌ها و عملکرد ثبت‌شده ({faInt(s.agents.length)})</summary>{s.agents.map(a=><div className="portfolio-agent" key={a.id}><strong>{a.name}</strong><p>{a.supervisorName} · {faInt(a.weekDone)} کار و {faInt(a.weekMinutes)} دقیقه در ۷ روز · آخرین ثبت {faDateTime(a.last)}</p></div>)}</details>}
 {monitor&&s.followups.length>0&&<details><summary>سوابق پیگیری (حداکثر ۵۰ مورد)</summary>{s.followups.map(f=><div className="portfolio-agent" key={f.id}><strong>{s.agents.find(a=>a.id===f.agent_id)?.name??'پشتیبان سابق'} · {faDate(f.due_date)} · {f.completed_at?'انجام شد':'باز'}</strong><p>{f.note}</p>{f.result&&<p>نتیجه: {f.result}</p>}</div>)}</details>}
 {children}
 </article>;
}
