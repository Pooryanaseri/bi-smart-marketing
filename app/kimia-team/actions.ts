'use server';
import {toLatinDigits} from '@/lib/digits.mjs';
import { redirect } from 'next/navigation';
import { getSessionClaims } from '@/lib/auth';
import { withTenant } from '@/lib/db';
import { guarded } from '@/lib/flash';
import { authProvider, loginIdentifier } from '@/lib/local-auth.mjs';
import { issueActivation, type Invitation } from '@/lib/activation.mjs';
import { revalidatePath } from 'next/cache';

export async function changeMember(form: FormData) {
  return guarded(async () => {
    const claims = await getSessionClaims('/kimia-team');
    if (!claims) redirect('/login');
    const field = (key: string) => String(form.get(key) ?? '').trim();
    const op = field('op');
    const invitations:Invitation[]=[];
    const payload: Record<string, string | string[]> = {};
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
        const issued=await issueActivation(payload.name+' · '+(phone||email));
        payload.password_verifier=issued.verifier;
        invitations.push(issued.invitation);
      }
      if (authProvider() === 'supabase') {
        if (!/^[a-f0-9]{8}(?:-[a-f0-9]{4}){3}-[a-f0-9]{12}$/i.test(field('external')))
          throw new Error('شناسهٔ حساب تأییدشده را وارد کنید.');
        payload.external = field('external');
      }
    } else {
      payload.person = field('person');
      if (op === 'delete') {
        if (!payload.person || field('confirm') !== payload.person) throw new Error('حذف عضو را تأیید کنید.');
        payload.confirm = field('confirm');
      }
      if (op === 'handoff' || (['pause','delete'].includes(op) && field('supervisor'))) {
        if (!field('supervisor')) throw new Error('سرپرست جایگزین را انتخاب کنید.');
        payload.supervisor = field('supervisor');
        payload.reports = form.getAll('reports').map(String);
      }
      if (op === 'transfer') {
        if (!field('supervisor')) throw new Error('مربی مسئول را انتخاب کنید.');
        if (field('supervisor') !== 'admin') payload.supervisor = field('supervisor');
      }
      if (field('store')) payload.store = field('store');
    }
    await withTenant(claims, async (db) => {
      if(op==='capacity'){
        const value=toLatinDigits(field('capacity'));
        if(!/^\d{1,6}$/.test(value)||Number(value)>100000)throw Error('ظرفیت را به تعداد فروشگاه وارد کنید.');
        await db.query('select app.manage_capacity($1,$2)',[field('person'),Number(value)]);
        return;
      }
      if (payload.reports && !(await db.query("SELECT public.kimia_team_board()->>'handoff' AS ready")).rows[0].ready)
        throw new Error('ابتدا به‌روزرسانی واگذاری تیم را نصب کنید.');
      await db.query('select public.kimia_team_change($1,$2::jsonb)', [op, JSON.stringify(payload)]);
    });
    if (op === 'delete') revalidatePath('/', 'layout');
    revalidatePath('/oversight');
    revalidatePath('/kimia-team');
    const destination='/kimia-team?done=' + encodeURIComponent(op);
    if(invitations.length)return {invitations,destination};
    redirect(destination);
  });
}
