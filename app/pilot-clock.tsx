'use client';
import {useState,useEffect} from 'react';
import {usePathname} from 'next/navigation';
import {sampleNames as tasks} from '@/lib/sample-names';
import { logSample } from './sample-action';
const goals=[10,20,15,10,null,null,300,null,null,null,null,null,null];
type Sample={token?:string;store?:string;sent?:boolean;task:number;seconds:number;ok:boolean;day:string};
type Session={rows:Sample[];active?:{task:number;start:number;store?:string;share?:boolean}};
export function PilotClock({scope,coach,store}:{scope:string;coach:boolean;store:string}){
 const path=usePathname();
 const [s,set]=useState<Session>({rows:[]});
 const [error,fail]=useState(false);
 const [share,allow]=useState(false);
 const [task,pick]=useState(0);
 const key='pilot-v1-'+scope;
 useEffect(()=>{try{set(JSON.parse(sessionStorage.getItem(key)||'{"rows":[]}'))}catch{fail(true)}},[key]);
 function save(value:Session){
   try{sessionStorage.setItem(key,JSON.stringify(value));set(value)}catch{fail(true)}
 }
 function stop(ok:boolean){
   if(!s.active)return;
   const row:Sample={task:s.active.task,seconds:Math.max(0,Math.round((Date.now()-s.active.start)/100)/10),ok,day:new Intl.DateTimeFormat('en-CA',{timeZone:'Asia/Tehran'}).format(new Date()),store:s.active.store,token:s.active.share?crypto.randomUUID():undefined};
   save({rows:[...s.rows,row]});
 }
 if (!s.active&&!['/settings','/support'].includes(path))return null;
 const csv=['روز,فعالیت,ثانیه,موفق',...s.rows.map(r=>[r.day,tasks[r.task],r.seconds,r.ok?'بله':'خیر'].join(','))].join('\r\n');
 return <details className="home-more" open={!!s.active||undefined}>
 <summary>{s.active?'در حال سنجش · '+tasks[s.active.task]:'سنجش زمان فعالیت‌ها · پایلوت اختیاری'}</summary>
 {error?<p role="alert">ذخیره موقت در مرورگر امکان‌پذیر نیست.</p>:s.active?<div className="agile-row">
 <button type="button" className="btn" onClick={()=>stop(true)}>انجام شد</button>
 <button type="button" className="btn" onClick={()=>stop(false)}>ناموفق</button>
 <button type="button" className="btn" onClick={()=>save({rows:s.rows})}>لغو زمان‌گیری</button>
 </div>:<>
 <p>پس از شروع، کار را در همین تب انجام دهید و نتیجه را ثبت کنید. زمان انتظار هم محاسبه می‌شود. نمونه‌ها در همین تب می‌مانند مگر مربی ثبت در گزارش تیم را انتخاب کند. پیش از بستن تب خروجی بگیرید. زمان هر کار را فقط در یک دسته ثبت کنید. این نمونه‌ها به زمان ماهانه اضافه نمی‌شوند.</p>
 <label>فعالیت<select value={task} onChange={e=>pick(Number(e.target.value))}>{tasks.map((t,i)=><option key={t} value={i}>{t}</option>)}</select></label>
  {coach&&<label><input type="checkbox" checked={share} onChange={e=>allow(e.target.checked)}/> آماده‌سازی برای ثبت زمان در گزارش مدیر و سرپرست همین فروشگاه</label>}
 <button type="button" className="btn" onClick={()=>save({...s,active:{task,start:Date.now(),store,share:coach&&share}})}>شروع زمان‌گیری</button>
 </>}
 {tasks.map((t,i)=>{
   const all=s.rows.filter(r=>r.task===i),ok=all.filter(r=>r.ok).map(r=>r.seconds).sort((a,b)=>a-b);
   if(!all.length)return null;
   const mid=(ok[Math.floor((ok.length-1)/2)]+ok[Math.floor(ok.length/2)])/2;
   return <p key={i}>{t} · {ok.length} موفق از {all.length} · جمع زمان با تلاش‌های ناموفق {(all.reduce((sum,r)=>sum+r.seconds,0)/60).toFixed(1)} دقیقه {ok.length?' · میانه موفق‌ها '+mid.toFixed(1)+' ثانیه':''}{goals[i]?' · هدف زیر '+goals[i]+' ثانیه':''}</p>
 })}
 {coach&&!s.active&&s.rows.filter(r=>r.token&&!r.sent).map(r=><form key={r.token} action={async()=>{
   try{
     if(await logSample(r.token!,r.store!,r.task,Math.max(1,Math.round(r.seconds)),r.ok)){
       const current:Session=JSON.parse(sessionStorage.getItem(key)??'{}');
       save({...current,rows:current.rows.map(x=>x.token===r.token?{...x,sent:true}:x)});
     }else alert('برای ثبت نمونه وارد همان فروشگاه شوید و دسترسی ثبت کار را بررسی کنید.');
   }catch{alert('ثبت نشد. دوباره تلاش کنید.')}
 }}><button className="btn">ثبت در گزارش تیم · {tasks[r.task]} · {r.seconds} ثانیه</button></form>)}
 {s.rows.some(r=>r.sent)&&<p>نمونه‌های ثبت‌شده در گزارش تیم · {s.rows.filter(r=>r.sent).length}</p>}
 {!!s.rows.length&&<a download="pilot.csv" href={'data:text/csv;charset=utf-8,'+encodeURIComponent('\uFEFF'+csv)}>خروجی سنجش این تب</a>}
 </details>
}
