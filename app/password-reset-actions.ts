'use server';
import { getSessionClaims } from '@/lib/auth';
import { withTenant } from '@/lib/db';
import { guarded } from '@/lib/flash';
import { issueActivation } from '@/lib/activation.mjs';
import { redirect } from 'next/navigation';
export async function resetManagedPassword(form: FormData) {
  return guarded(async () => {
    const target = String(form.get('person') ?? '');
    const route = form.get('route') === 'team' ? '/team' : '/kimia-team';
    const claims = await getSessionClaims(route);
    if (!claims) redirect('/login');
    if (!/^[a-f0-9-]{36}$/i.test(target)) throw new Error('شناسه عضو درست نیست.');
    const { verifier, invitation } = await issueActivation('عضو انتخاب‌شده');
    await withTenant(claims, (db) =>
      db.query('SELECT public.reset_managed_password($1,$2)', [target, verifier]),
    );
    return { invitations: [invitation], destination: route + '?done=reset' };
  });
}
