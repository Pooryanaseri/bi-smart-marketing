'use server';
import { cookies } from 'next/headers';
import { revalidatePath } from 'next/cache';
import { redirect } from 'next/navigation';
import { cookieOptions, getSessionClaims, REFRESH_COOKIE, REFRESH_MAX_AGE_S, SESSION_COOKIE } from '@/lib/auth';
import { withTenant } from '@/lib/db';
import { guarded } from '@/lib/flash';
import { authProvider } from '@/lib/local-auth.mjs';
import { refreshLocal } from '@/lib/local-session';

export async function enterOwnedStore(form: FormData) {
  return guarded(async () => {
    const claims = await getSessionClaims('/admin');
    if (!claims || authProvider() !== 'local') redirect('/login');
    const seller = String(form.get('seller') ?? '');
    const jar = await cookies();
    const token = jar.get(REFRESH_COOKIE)?.value;
    if (!token) throw new Error('برای ورود به فروشگاه دوباره وارد حساب شوید.');
    await withTenant(claims, db => db.query('SELECT public.operator_select_owned($1)', [seller]));
    const session = await refreshLocal(token);
    if (!session || session === 'busy') throw new Error('نشست تازه نشد. دوباره وارد حساب شوید.');
    jar.set(SESSION_COOKIE, session.accessToken, cookieOptions(session.expiresIn));
    jar.set(REFRESH_COOKIE, session.refreshToken, cookieOptions(REFRESH_MAX_AGE_S));
    revalidatePath('/', 'layout');
    redirect('/');
  });
}
