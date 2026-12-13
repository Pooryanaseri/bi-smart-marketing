'use server';
import { cookies } from 'next/headers';
import { redirect } from 'next/navigation';
import { getSessionClaims } from '@/lib/auth';
import { guarded } from '@/lib/flash';
import { withTenant } from '@/lib/db';

async function owner() {
  const claims=await getSessionClaims('/settings');
  if (claims?.seller_role!=='owner') throw new Error('فقط مالک می‌تواند شعبه و دستگاه را مدیریت کند.');
  return claims;
}
export async function addBranch(data:FormData) {
  return guarded(async()=>{
    await withTenant(await owner(),db=>db.query('SELECT public.pos_add_branch($1)',[data.get('name')]));
    redirect('/settings/branches');
  });
}
export async function bindDevice(data:FormData) {
  return guarded(async()=>{
    const result=await withTenant(await owner(),db=>db.query('SELECT public.pos_bind_device($1,$2) AS token',[data.get('branch'),data.get('name')]));
    (await cookies()).set('kimia_pos',result.rows[0].token,{httpOnly:true,secure:process.env.NODE_ENV==='production',sameSite:'lax',path:'/pos',maxAge:31536000});
    redirect('/pos');
  });
}
export async function revokeDevice(data:FormData) {
  return guarded(async()=>{
    await withTenant(await owner(),db=>db.query('SELECT public.pos_revoke_device($1)',[data.get('device')]));
    redirect('/settings/branches');
  });
}
