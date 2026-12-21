'use server';
import { getSessionClaims } from '@/lib/auth';
import { withTenant } from '@/lib/db';
import { guarded } from '@/lib/flash';
import { hashPassword, validPassword } from '@/lib/password-auth.mjs';
import { redirect } from 'next/navigation';
export async function resetManagedPassword(form:FormData) {
 return guarded(async()=>{
  const target=String(form.get('person')??''),pw=String(form.get('initial_password')??'');
  const route=form.get('route')==='team'?'/team':'/kimia-team';
  const claims=await getSessionClaims(route);
  if(!claims)redirect('/login');
  if(!/^[a-f0-9-]{36}$/i.test(target)||!validPassword(pw))throw new Error('رمز اولیه حداقل ۱۵ نویسه لازم دارد.');
  const verifier=await hashPassword(pw);
  await withTenant(claims,db=>db.query('SELECT public.reset_managed_password($1,$2)',[target,verifier]));
  redirect(route+'?done=reset');
 });
}
