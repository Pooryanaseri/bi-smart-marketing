import {redirect} from 'next/navigation';
import {getSessionClaims} from '@/lib/auth';
import {withTenant} from '@/lib/db';
import {faInt} from '@/lib/format';
import type {Pair} from '@/modules/customer-intelligence/identity';
async function decide(a:string,b:string,choice:string,stamp:string){
 'use server';
 const c=await getSessionClaims('/customers');
 if(c?.seller_role!=='owner')redirect('/');
 try{await withTenant(c,db=>db.query('SELECT app.review_customer_pair($1,$2,$3,$4)',[a,b,choice,stamp]))}
 catch{redirect('/customers?identity=retry#identities')}
 redirect('/customers?identity=done#identities');
}
export function Identities({rows,notice,page}:{rows:Pair[];notice?:string;page:number}){
 if(!rows.length&&!notice)return null;
 const start=(page-1)*10;
 return <details className="card card-body" id="identities" open={!!notice||page>1}>
 <summary>بررسی هویت مشتری · {faInt(rows[0]?.pending??0)} جفت در انتظار</summary>
 {notice&&<p role="status">{notice==='done'?'نظر شما ثبت شد.':'ثبت نشد. اطلاعات و انتخاب حساب اصلی را دوباره بررسی کنید.'}</p>}
 <p>شماره مشترک ممکن است خانوادگی باشد. فقط پس از بررسی هویت، حساب اصلی را انتخاب کنید. تجمیع خریدها در تحلیل مشتری قابل برگشت است و فاکتور، کیف پول و رضایت پیامک را تغییر نمی‌دهد.</p>
 {rows.map(r=><details key={r.a+r.b}>
 <summary>{r.first} و {r.second} · {r.decision==='same'?'تجمیع شده با حساب اول':r.decision==='different'?'دو نفر جدا':r.phone&&r.email?'تطابق موبایل و ایمیل':r.phone?'موبایل مشترک':'ایمیل مشترک'}</summary>
 {r.decision==='pending'?<>
 <form action={decide.bind(null,r.a,r.b,'same',r.stamp)}><button className="btn">تأیید و تجمیع با {r.first}</button></form>
 <form action={decide.bind(null,r.b,r.a,'same',r.reverse)}><button className="btn">تأیید و تجمیع با {r.second}</button></form>
 <form action={decide.bind(null,r.a,r.b,'different',r.stamp)}><button className="btn">دو نفر جدا هستند</button></form>
 </>:<form action={decide.bind(null,r.a,r.b,'undo',r.stamp)}><button className="btn">برگرداندن تصمیم</button></form>}
 </details>)}
 {page>1&&<a href={'/customers?pairs='+(page-1)+'#identities'}>قبلی </a>}
 {start+10<(rows[0]?.total??0)&&<a href={'/customers?pairs='+(page+1)+'#identities'}> بعدی</a>}
 </details>
}
