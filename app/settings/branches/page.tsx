import Link from 'next/link';
import { redirect } from 'next/navigation';
import { getSessionClaims } from '@/lib/auth';
import { withTenant } from '@/lib/db';
import { faInt } from '@/lib/format';
import { addBranch,bindDevice,revokeDevice } from './actions';

type Counts={invoices:number;amount:number|null;customers:number};
type Branch=Counts & {id:string;name:string};
type Device={id:string;name:string;branch:string};
type Overview={branches:Branch[];devices:Device[];total:Counts;other:Counts|null};
export default async function Branches() {
  const claims=await getSessionClaims('/settings');
  if(claims?.seller_role!=='owner') redirect('/');
  const report:Overview=await withTenant(claims,async db=>(await db.query('SELECT public.pos_overview() AS report')).rows[0].report);
  const row=(key:string,name:string,c:Counts)=><tr key={key}><th>{name}</th><td>{faInt(c.invoices)}</td><td>{faInt(c.amount??0)}</td><td>{faInt(c.customers)}</td></tr>;
  return <main className="shell"><header className="topbar"><h1>شعبه‌ها و صندوق‌ها</h1><Link className="btn" href="/pos">ورود به صندوق</Link></header>
    <section className="card card-body"><h2>فاکتورهای تکمیل‌شده · کل دوره</h2><div className="table-wrap"><table><thead><tr><th>شعبه</th><th>فاکتور</th><th>جمع مبلغ فاکتورها (تومان)</th><th>مشتری یکتا</th></tr></thead><tbody>
      {row('all','کل کسب‌وکار',report.total)}{report.branches.map(b=>row(b.id,b.name,b))}{report.other&&row('other','شعبه ثبت نشده',report.other)}
    </tbody></table></div></section>
    <section className="card card-body"><h2>تعریف شعبه</h2><form action={addBranch}><label>نام شعبه <input name="name" required maxLength={80}/></label><button className="btn">افزودن شعبه</button></form></section>
    {report.branches.length>0&&<section className="card card-body"><h2>اتصال همین مرورگر به شعبه</h2><p>روی رایانه یا گوشی صندوق، یک بار با حساب مالک این فرم را ثبت کنید. صندوق‌دار سپس با حساب خودش وارد می‌شود.</p>
      <form action={bindDevice}><label>شعبه <select name="branch" required>{report.branches.map(b=><option key={b.id} value={b.id}>{b.name}</option>)}</select></label>
      <label>نام دستگاه <input name="name" maxLength={80} required placeholder="دستگاه صندوق یک"/></label><button className="btn">اتصال و باز کردن صندوق</button></form></section>}
    {report.devices.length>0&&<section className="card card-body"><h2>دستگاه‌های فعال</h2>{report.devices.map(d=><form action={revokeDevice} key={d.id}><input type="hidden" name="device" value={d.id}/>{d.branch} · {d.name} <button className="btn">قطع دسترسی دستگاه</button></form>)}</section>}
  </main>;
}
