'use server';
import { redirect } from 'next/navigation';
import { getSessionClaims } from '@/lib/auth';
import { withTenant } from '@/lib/db';
import { guarded } from '@/lib/flash';
import { authProvider, loginIdentifier } from '@/lib/local-auth.mjs';
import { hashPassword, validPassword } from '@/lib/password-auth.mjs';
import { revalidatePath } from 'next/cache';

export async function changeMember(form: FormData) {
  return guarded(async () => {
    const claims = await getSessionClaims('/kimia-team');
    if (!claims) redirect('/login');
    const field = (key: string) => String(form.get(key) ?? '').trim();
    const op = field('op');
    const payload: Record<string, string> = {};
    if (op === 'create') {
      const phone = field('phone'),
        email = field('email');
      if (!phone && !email) throw new Error('شماره همراه یا ایمیل وارد کنید.');
      if (phone) {
        const id = loginIdentifier(phone);
        if (id?.kind !== 'phone' || /[a-z@]/i.test(phone)) throw new Error('شماره همراه معتبر وارد کنید.');
        payload.phone = id.value;
      }
      if (email) {
        const id = loginIdentifier(email);
        if (id?.kind !== 'email') throw new Error('ایمیل معتبر وارد کنید.');
        payload.email = id.value;
      }
      payload.name = field('name');
      const position = field('kind');
      payload.kind = position.startsWith('agent:') ? 'agent' : position;
      if (position.startsWith('agent:')) payload.supervisor = position.slice(6);
      if (authProvider() === 'local') {
        const password=String(form.get('initial_password')??'');
        if(!validPassword(password)) throw new Error('رمز اولیه باید حداقل ۱۵ نویسه باشد.');
        payload.password_verifier=await hashPassword(password);
      }
      if (authProvider() === 'supabase') {
        if (!/^[a-f0-9]{8}(?:-[a-f0-9]{4}){3}-[a-f0-9]{12}$/i.test(field('external')))
          throw new Error('شناسهٔ حساب تأییدشده را وارد کنید.');
        payload.external = field('external');
      }
    } else {
      payload.person = field('person');
      if (op === 'transfer') {
        if (!field('supervisor')) throw new Error('مسئول پشتیبان را انتخاب کنید.');
        if (field('supervisor') !== 'admin') payload.supervisor = field('supervisor');
      }
      if (field('store')) payload.store = field('store');
    }
    await withTenant(claims, (db) =>
      db.query('select public.kimia_team_change($1,$2::jsonb)', [op, JSON.stringify(payload)]),
    );
    revalidatePath('/oversight');
    revalidatePath('/kimia-team');
    redirect('/kimia-team?done=' + encodeURIComponent(op));
  });
}
