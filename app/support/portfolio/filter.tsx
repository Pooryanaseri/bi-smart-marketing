'use client';
import { useState, type ReactNode } from 'react';
import { faInt } from '@/lib/format';
export type FilterEntry = {id:string;name:string;search:string;priority:number;behind:boolean;renewal:boolean;noAgent:boolean;supervisors:string[];card:ReactNode};
export function PortfolioFilter({entries,supervisors=[],exceptions=false,initialScope='all'}:{entries:FilterEntry[];supervisors?:{id:string;name:string}[];exceptions?:boolean;initialScope?:string}) {
 const [q,setQ]=useState(''), [filter,setFilter]=useState(exceptions?'attention':'all'), [scope,setScope]=useState(initialScope),[page,setPage]=useState(1);
 const normalize=(v:string)=>v.trim().toLocaleLowerCase('fa').replace(/ي/g,'ی').replace(/ك/g,'ک');
 const filtered=entries.filter(e=>normalize(e.search).includes(normalize(q)) && (scope==='all'||e.supervisors.includes(scope)) && (filter==='all'||(filter==='attention'&&e.priority>=2)||(filter==='urgent'&&e.priority===3)||(filter==='goal'&&e.behind)||(filter==='renewal'&&e.renewal)||(filter==='unassigned'&&e.noAgent)));
 const total=Math.max(1,Math.ceil(filtered.length/4)), current=Math.min(page,total);
 return <section className="portfolio-list" aria-label="کسب‌وکارها">
 <nav className="inline-form" aria-label="اولویت رسیدگی">{[['urgent','فوری'],['unassigned','بدون مربی'],['all','همه']].map(([value,label])=><button type="button" className="btn" aria-pressed={filter===value} key={value} onClick={()=>{setFilter(value);setPage(1);setQ('')}}>{label}</button>)}</nav>
 <div className="card card-body portfolio-filters">
 <label>جست‌وجوی کسب‌وکار یا مربی<input value={q} onChange={e=>{setQ(e.target.value);if(exceptions)setFilter(e.target.value?'all':'attention');setPage(1)}} placeholder="نام کسب‌وکار یا مربی" /></label>
 <label>وضعیت<select value={filter} onChange={e=>{setFilter(e.target.value);setPage(1)}}> {exceptions&&<option value="attention">نیازمند راهبری</option>}<option value="all">همه وضعیت‌ها</option><option value="urgent">نیازمند اقدام فوری</option><option value="goal">عقب‌تر از هدف درآمد</option><option value="renewal">اشتراک رو به پایان یا پایان‌یافته</option>{supervisors.length>0&&<option value="unassigned">بدون مربی فعال</option>}</select></label>
 {supervisors.length>0&&<label>تیم<select value={scope} onChange={e=>{setScope(e.target.value);setPage(1)}}><option value="all">همه کسب‌وکارها</option>{supervisors.map(x=><option key={x.id} value={x.id}>{x.name}</option>)}</select></label>}
 </div>
 {exceptions&&filter!=='all'&&<button type="button" className="btn" onClick={()=>{setFilter('all');setQ('');setPage(1)}}>همه فروشگاه‌ها</button>}
 <p className="muted" aria-live="polite">{faInt(filtered.length)} کسب‌وکار · مرتب‌شده بر اساس اولویت رسیدگی</p>
 {!filtered.length&&<p className="notice">{filter==='attention'&&!q?'فعلاً موردی برای مداخله نداری.':'کسب‌وکاری مطابق فیلتر پیدا نشد.'}</p>}
 <div className="portfolio-grid">{filtered.slice((current-1)*4,current*4).map(e=><div key={e.id}>{e.card}</div>)}</div>
 {total>1&&<nav className="inline-form" aria-label="صفحه‌بندی"><button type="button" className="btn" disabled={current<=1} onClick={()=>setPage(current-1)}>قبلی</button><span>{faInt(current)} از {faInt(total)}</span><button type="button" className="btn" disabled={current>=total} onClick={()=>setPage(current+1)}>بعدی</button></nav>}
 </section>;
}
