'use server';
import { redirect } from 'next/navigation';
import { getSessionClaims } from '@/lib/auth';
import { withTenant } from '@/lib/db';
import { guarded } from '@/lib/flash';
import { authProvider } from '@/lib/local-auth.mjs';
import { UUID, visitChange } from '@/modules/monitor/visits';

export async function openStoreMonitor(form: FormData) {
  return guarded(async()=>{
    const claims=await getSessionClaims('/oversight');
    if (!claims?.kimia_team || !claims.session_family || authProvider()!=='local') throw new Error('این مسیر ویژهٔ حساب تیم با ورود داخلی کیمیا است.');
    const seller=String(form.get('seller')??'').toLowerCase();
    if (!UUID.test(seller)) throw new Error('کسب‌وکار نامعتبر است.');
    const id=await withTenant(claims,db=>visitChange(db,'enter',seller,true));
    if (!id) throw new Error('زمینهٔ مشاهده ایجاد نشد.');
    redirect('/oversight/store/'+seller+'?visit='+id);
  });
}
export async function closeStoreMonitor() {
  return guarded(async()=>{
    const claims=await getSessionClaims('/oversight');
    if (claims?.kimia_team && claims.session_family) await withTenant(claims,db=>visitChange(db,'return'));
    redirect('/oversight');
  });
}
