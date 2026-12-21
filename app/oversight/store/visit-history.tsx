import {faDateTime} from '@/lib/format';
import type {Visit} from '@/modules/monitor/visits';

const kind={admin:'مدیر اپ',lead:'سرپرست',support:'پشتیبان'};
const reasons={switch:'تغییر کسب‌وکار',return:'بازگشت به میز کار',logout:'خروج از حساب'};
export function VisitHistory({visits}:{visits:Visit[]|null}) {
  if (visits===null) return null;
  return <section className="card card-body"><h2>سوابق ورود به کسب‌وکارها</h2>
    <p className="muted">آخرین ۱۰۰ زمینهٔ ورود ثبت‌شده. نشست باز به معنای فعالیت پیوسته نیست. بستن مرورگر بدون خروج، زمان خروج قطعی ندارد.</p>
    {!visits.length?<p>هنوز ورود ثبت نشده است.</p>:<div className="table-wrap"><table className="table-stack">
      <thead><tr>{['عضو تیم','کسب‌وکار','ورود','خروج ثبت‌شده','وضعیت'].map(x=><th key={x}>{x}</th>)}</tr></thead>
      <tbody>{visits.map(v=><tr key={v.id}><td>{v.name} · {kind[v.kind]}</td><td>{v.store}</td>
        <td>{faDateTime(v.entered_at)}</td><td>{faDateTime(v.ended_at)}</td>
        <td>{v.reason?reasons[v.reason]:v.state==='expired'?'نشست پایان یافته؛ بدون خروج ثبت‌شده':'زمینه باز'}</td></tr>)}</tbody>
    </table></div>}
  </section>;
}
