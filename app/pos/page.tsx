import {followUpTeam} from "@/modules/inquiries";
import {CounterWork} from '../support/shop-road';
import Missed from '../sell/missed';
import { InstallApp } from '../install-app';
import Link from 'next/link';
import { cookies } from 'next/headers';
import { redirect } from 'next/navigation';
import { registerSession } from '@/lib/auth';
import { withTenant } from '@/lib/db';
import { listSellProducts } from '@/modules/quick-sale';
import { QuickSaleForm } from '../sell/form';

export const metadata={title:'صندوق کیمیا',manifest:'/pos/manifest.webmanifest'};
export default async function POS({searchParams}:{searchParams:Promise<{ok?:string;inv?:string}>}) {
  const {claims, restricted}=await registerSession();
  if (!claims) redirect('/login');
  if (claims.kimia_team) redirect('/kimia-team');
  if (claims.seller_role==='support') redirect('/support');
  const logout=<form method="post" action="/api/logout"><button className="btn">خروج از حساب</button></form>;
  const token=(await cookies()).get('kimia_pos')?.value;
  const station=token && /^[a-f0-9-]{36}$/i.test(token) ? await withTenant(claims,async db=>(await db.query('SELECT public.pos_station($1) AS s',[token])).rows[0].s) : null;
  if (!station) return <main className="shell"><h1>صندوق کیمیا</h1><p>این مرورگر به شعبهٔ فعالی متصل نیست. از مالک بخواهید در تنظیمات شعبه‌ها، همین مرورگر را متصل کند.</p><a className="btn" href="/pos">بررسی دوباره اتصال</a>{logout}{!restricted && claims.seller_role==='owner'&&<Link className="btn" href="/settings/branches">اتصال دستگاه به شعبه</Link>}</main>;
  const products=await withTenant(claims,listSellProducts);
  const q=await searchParams;
 const industry=await withTenant(claims,async db=>(await db.query("select coalesce(b.industry_key,s.industry,'other') k from public.sellers s left join public.business_profiles b on b.seller_id=s.id where s.id=app.current_seller_id()")).rows[0]?.k??'other');
  return <main className="shell sell"><header className="topbar"><h1>صندوق {station.branch}</h1><span>{station.device}</span>{logout}</header>
    <InstallApp />
    <><CounterWork claims={claims} station/><Missed team={await withTenant(claims,followUpTeam)} products={products} industry={industry}/><div id="purchase"/></>
    <p><a className="btn btn-primary" href="/pos-local/register.html">ثبت فروش آفلاین و انتقال فاکتورها</a></p>
    {q.ok&&/^[A-Z]-\d{6}$/.test(q.ok)&&<p role="status" className="notice">فروش {q.ok} ثبت شد.</p>}
    {products.length ? <QuickSaleForm key={q.inv??'new'} pos products={products} defaultChannel=""/> : <p>برای ثبت فروش ابتدا کالاهای فروشگاه را تعریف کنید.</p>}
  </main>;
}
