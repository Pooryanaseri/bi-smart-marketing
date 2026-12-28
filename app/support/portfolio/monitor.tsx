import {openStoreMonitor} from '../../oversight/store/actions';
import Link from 'next/link';
import { faInt } from '@/lib/format';
import { comparePortfolio } from '@/lib/support-priority.mjs';
import { scoredStore, type PortfolioStore, type PortfolioAgent } from '@/modules/support/portfolio';
import { StoreCard, StatTiles } from './card';
import { PortfolioFilter } from './filter';

type Team = {id:string;name:string;enabled?:boolean};
type Person = {id:string;name:string;supervisor:string|null;enabled:boolean;kind:string};
export function MonitorPortfolio({stores,role,uid,people,leads}:{stores:PortfolioStore[];role:string;uid:string;people:Person[];leads:Team[]}) {
 const ranked=stores.map(s=>scoredStore(s)).sort(comparePortfolio);
 const supervisors=new Map<string,string>(leads.map(l=>[l.id,l.name]));
 if(role==='lead')supervisors.set(uid,'تیم من');
 for(const s of stores)for(const a of s.agents)if(a.supervisor&&!supervisors.has(a.supervisor))supervisors.set(a.supervisor,a.supervisorName);
 const teams=[...Array.from(supervisors,([id,name])=>({id,name})),{id:'direct',name:'پشتیبان‌های مستقیم / بدون سرپرست'},{id:'unassigned',name:'بدون پشتیبان فعال'}];
 const assigned=new Map<string,PortfolioAgent>(); for(const s of stores)for(const a of s.agents)assigned.set(a.id,a);
 const own=ranked.filter(s=>s.agents.some(a=>a.supervisor===uid));
 const counts=(ss:typeof ranked)=>({urgent:ss.filter(s=>s.signal.priority===3).length,behind:ss.filter(s=>s.signal.behind).length,due:ss.reduce((n,s)=>n+Number(s.due??0),0)});
 const total=counts(ranked);
 return <section className="portfolio-shell" aria-label="راهبری کل کسب‌وکارها">
 <h2>{role==='admin'?'داشبورد مدیر اپ':'داشبورد سرپرست پشتیبانی'}</h2>
 <StatTiles items={[
 ['کسب‌وکارهای فعال سامانه',stores.length],['پشتیبان دارای فروشگاه',assigned.size],['بدون پشتیبان فعال',stores.filter(s=>!s.agents.length).length],['نیازمند اقدام فوری',total.urgent],['عقب از هدف درآمد',total.behind],['پیگیری‌های سررسیدشده',total.due],['اشتراک رو به پایان / پایان یافته',ranked.filter(s=>s.signal.renewal).length],['پیشنهادهای منتظر مالک',ranked.reduce((n,s)=>n+Number(s.pending??0),0)]
 ]}/>
 {role==='lead'&&<section className="card card-body"><h3>تیم من</h3><StatTiles items={[
 ['اعضای فعال تیم',people.filter(p=>p.kind==='agent'&&p.enabled).length],['کسب‌وکارهای تیم من',own.length],['نیازمند اقدام فوری در تیم',counts(own).urgent],['کار ثبت‌شده تیم در ۷ روز',own.reduce((n,s)=>n+s.agents.filter(a=>a.supervisor===uid).reduce((sum,a)=>sum+Number(a.weekDone),0),0)]
 ]}/><p className="muted">آمار کسب‌وکارها یکتا است. عددهای فروشگاه ممکن است حاصل همکاری چند تیم باشند.</p></section>}
 {role==='admin'&&<details className="home-more"><summary>عملکرد تیم‌ها و بار کاری</summary><div className="portfolio-grid">{teams.filter(t=>t.id!=='unassigned').map(t=>{
   const members=(a:PortfolioAgent)=>(a.supervisor??'direct')===t.id;
   const ss=ranked.filter(s=>s.agents.some(members));
   const peopleInTeam=people.filter(p=>p.kind==='agent'&&(p.supervisor??'direct')===t.id&&p.enabled);
   const activeAgents=new Set(ss.flatMap(s=>s.agents.filter(members).map(a=>a.id)));
   return <article key={t.id} className="card card-body portfolio-card"><h3>{t.name}</h3><p>{faInt(ss.length)} کسب‌وکار · {faInt(activeAgents.size)} پشتیبان دارای فروشگاه · {faInt(peopleInTeam.filter(p=>!activeAgents.has(p.id)).length)} عضو فعال بدون فروشگاه</p><p>{faInt(counts(ss).urgent)} کسب‌وکار فوری · {faInt(ss.reduce((n,s)=>n+s.agents.filter(members).reduce((sum,a)=>sum+Number(a.weekDone),0),0))} کار ثبت‌شده در ۷ روز</p><p className="muted">تخصیص و انتقال در مدیریت تیم</p></article>;
 })}</div></details>}
 <p className="muted">اولویت‌ها بر اساس هشدارهای قابل مشاهده محاسبه می‌شوند؛ رتبه، اثر قطعی پشتیبان بر فروش را نشان نمی‌دهد. در فروشگاه مشترک، آمار کل فقط یک بار محاسبه می‌شود؛ آمار گروه‌ها ممکن است هم‌پوشانی داشته باشد.</p>
 <Link className="btn" href="/kimia-team">تخصیص کسب‌وکار و مدیریت اعضا</Link>
 <PortfolioFilter exceptions entries={ranked.map(s=>({id:s.id,name:s.name,search:[s.name,...s.agents.flatMap(a=>[a.name,a.supervisorName])].join(' '),priority:s.signal.priority,behind:s.signal.behind,renewal:s.signal.renewal,noAgent:s.agents.length===0,supervisors:s.agents.length?[...new Set(s.agents.map(a=>a.supervisor??'direct'))]:['unassigned'],card:<StoreCard s={s} monitor><form action={openStoreMonitor}><input type="hidden" name="seller" value={s.id}/><button className="btn btn-primary">ورود به کسب‌وکار (مشاهده)</button></form><Link className="btn" href="/kimia-team">مدیریت تخصیص و تیم</Link>{Number(s.openCases)>0&&<a className="btn" href="#support-cases">پرونده‌های رسیدگی</a>}</StoreCard>}))} supervisors={teams} initialScope={role==='lead'?uid:'all'}/>
 </section>;
}
