'use server';
import { redirect } from 'next/navigation';
import { getSessionClaims } from '@/lib/auth';
import { withTenant } from '@/lib/db';
import { guarded } from '@/lib/flash';
import { FA_DIGITS, latinDigit } from '@/lib/digits.mjs';

export async function manage(form: FormData) {
  return guarded(async () => {
    const claims = await getSessionClaims('/oversight');
    if (!claims) redirect('/login');
    const op = String(form.get('op'));
    let message = String(form.get('message') ?? '').trim();
    if(op==='file'&&form.has('replacement')&&message.length>=5)message='درخواست تغییر مربی · '+message.slice(0,1970);
    if (op === 'phone') message = message.replace(FA_DIGITS, latinDigit).replace(/[ ()-]/g, '');
    const payload = {
      message,
      id: form.get('id') || null,
      person: form.get('person') || null,
      score: form.get('score'),
    };
    const id = await withTenant(
      claims,
      async (db) =>
        (await db.query('SELECT public.support_manage($1,$2::jsonb) AS id', [op, JSON.stringify(payload)])).rows[0].id,
    );
    const target = ['file', 'rate', 'reopen'].includes(op) ? '/care' : '/oversight';
    redirect(target + '?saved=1' + (id ? '#case-' + id : ''));
  });
}
