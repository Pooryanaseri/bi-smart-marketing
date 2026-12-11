import { redirect } from 'next/navigation';
import { withPublicActions } from '@/lib/db';
import { faInt } from '@/lib/format';

export const dynamic = 'force-dynamic';
const valid = /^[0-9a-f]{8}-(?:[0-9a-f]{4}-){3}[0-9a-f]{12}$/i;
type Item = {name:string; price:number};
type Letter = {store:string; invite:boolean; saved:boolean; used:boolean; choice:number|null; pct:number; packages:Item[][]; code:string; expires:string};
async function read(token:string, month:number|null=null, day:number|null=null, choice:number|null=null):Promise<Letter|null> {
  if (!valid.test(token)) return null;
  return withPublicActions(async db => (await db.query('SELECT public.birthday_link($1,$2,$3,$4) AS letter',[token,month,day,choice])).rows[0].letter);
}
async function unsubscribe(data:FormData) {
  'use server';
  const token=String(data.get('token'));
  if (valid.test(token)) await withPublicActions(db=>db.query('SELECT public.birthday_unsubscribe($1)',[token]));
  redirect('/birthday/'+(valid.test(token)?token:'invalid')+'?unsubscribed=1');
}
async function submit(data:FormData) {
  'use server';
  const token=String(data.get('token'));
  if (!valid.test(token)) redirect('/birthday/invalid');
  const val=(key:string) => data.has(key) && /^\d{1,2}$/.test(String(data.get(key))) ? Number(data.get(key)) : null;
  const result=await read(token,val('month'),val('day'),val('choice'));
  redirect('/birthday/'+token+(result?.invite && !result.saved ? '?invalid=1' : ''));
}
export default async function Birthday({params,searchParams}:{params:Promise<{token:string}>;searchParams:Promise<{invalid?:string;unsubscribed?:string}>}) {
  const {token}=await params;
  const letter=await read(token);
  const invalid=(await searchParams).invalid;
  const options=(n:number)=>Array.from({length:n},(_,i)=><option value={i+1} key={i}>{faInt(i+1)}</option>);
  return <main className="shell"><section className="card"><div className="card-body">
    <h1>{letter?.store} · هدیه تولد</h1>
    {(await searchParams).unsubscribed ? <p>درخواست لغو پیامک ثبت شد.</p> : !letter ? <p>این پیوند معتبر نیست یا مهلت آن پایان یافته است.</p> : letter.invite ?
      letter.saved ? <p>روز و ماه تولدتان ثبت شد.</p> :
      <form action={submit}><input type="hidden" name="token" value={token}/><p>برای دریافت پیام تولد، روز و ماه شمسی تولدتان را انتخاب کنید.</p>
        <label>روز <select name="day" required defaultValue=""><option disabled value="">انتخاب</option>{options(31)}</select></label>
        <label>ماه <select name="month" required defaultValue=""><option disabled value="">انتخاب</option>{options(12)}</select></label>
        {invalid && <p role="alert">روز انتخابی برای این ماه معتبر نیست.</p>}<button className="btn btn-primary">ثبت تاریخ تولد</button></form>
      : <><p>تولدتان مبارک! اعتبار هدیه تا {new Intl.DateTimeFormat('fa-IR',{dateStyle:'long',timeZone:'Asia/Tehran'}).format(new Date(Date.parse(letter.expires)-1))} است.</p>
        {letter.used ? <p>این هدیه روی فاکتورتان اعمال شده است.</p> : letter.choice!==null ?
          <p>انتخاب شما ثبت شد · {letter.choice===0?'تخفیف خرید':letter.packages[letter.choice-1].map(i=>i.name).join(' + ')} · کد {letter.code}. هنگام خرید شماره همراهتان را اعلام کنید.</p> :
          <form action={submit}><input type="hidden" name="token" value={token}/>
            <label><input required type="radio" name="choice" value="0"/>کد تخفیف {faInt(letter.pct)}٪ خرید</label>
            {letter.packages.map((items,index)=>{const total=items.reduce((sum,i)=>sum+i.price,0);return <p key={index}><label><input type="radio" name="choice" value={index+1}/>
              {items.map(i=>i.name).join(' + ')} · هر کالا یک عدد · قیمت با تخفیف {faInt(total-Math.round(total*letter.pct/100))} تومان</label></p>})}
            <button className="btn btn-primary">ثبت انتخاب نهایی</button></form>}</>}
    {letter && <form action={unsubscribe}><input type="hidden" name="token" value={token}/><button className="btn">لغو پیامک‌های فروشگاه</button></form>}
  </div></section></main>;
}
