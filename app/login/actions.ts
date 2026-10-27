'use server';

import { cookies, headers } from 'next/headers';
import { redirect } from 'next/navigation';
import { guarded } from '@/lib/flash';
import { withTenant } from '@/lib/db';
import { cookieOptions, LOGIN_EMAIL_COOKIE, REFRESH_COOKIE, REFRESH_MAX_AGE_S, SESSION_COOKIE, verifySessionToken } from '@/lib/auth';
import { authConfigFromEnv, logout, sendCode, verifyCode } from '@/lib/gotrue.mjs';
import { authProvider, loginIdentifier } from '@/lib/local-auth.mjs';
import { requestLocalCode, requestSignup, signupEnabled, verifyLocalCode } from '@/lib/local-session';

const EMAIL_RE = /^[^\s@]{1,64}@[^\s@]{1,255}\.[^\s@]{2,}$/;
const CODE_RE = /^\d{6,10}$/;
const toLatinDigits = (s: string) => s.replace(/[۰-۹]/g, (d) => String('۰۱۲۳۴۵۶۷۸۹'.indexOf(d))).replace(/[٠-٩]/g, (d) => String('٠١٢٣٤٥٦٧٨٩'.indexOf(d)));

function config() {
  const cfg = authConfigFromEnv();
  if (!cfg) throw new Error('SUPABASE_URL and SUPABASE_ANON_KEY are not set');
  return cfg;
}

/** Signup (0116, 0120): store name + mobile and/or email -> the same code step as the login; the store exists once the code is proven. */
async function signupAction_(formData: FormData) {
  if (!signupEnabled()) redirect('/login');
  const rawPhone = String(formData.get('phone') ?? '').trim(), rawEmail = String(formData.get('email') ?? '').trim();
  const phone = rawPhone ? loginIdentifier(rawPhone) : null, email = rawEmail ? loginIdentifier(rawEmail) : null;
  const store = String(formData.get('store') ?? '').trim().replace(/\s+/g, ' ');
  if (!rawPhone && !rawEmail) redirect('/signup?error=contact');
  if (rawPhone && phone?.kind !== 'phone') redirect('/signup?error=phone');
  if (rawEmail && email?.kind !== 'email') redirect('/signup?error=email');
  if (store.length < 2 || store.length > 80) redirect('/signup?error=store');
  if (formData.get('terms') !== 'yes') redirect('/signup?error=terms');
  const ip = (await headers()).get('x-forwarded-for')?.split(',')[0]?.trim() || null;
  const { r, to } = await requestSignup(phone?.value ?? null, email?.value ?? null, store, ip);
  if (r === 'rate') redirect('/signup?error=rate');
  if (r === 'unavailable') redirect('/signup?error=unavailable');
  (await cookies()).set(LOGIN_EMAIL_COOKIE, to, cookieOptions(15 * 60));
  redirect('/login?step=code');
}

/** Step 1: email or mobile (local login, 0120) -> one-time code. The same answer for known and unknown ones. */
async function requestCodeAction_(formData: FormData) {
  const raw = String(formData.get('email') ?? '');
  if (authProvider() === 'local') {
    const id = loginIdentifier(raw);
    if (!id) redirect('/login?error=identifier');
    // the first address in x-forwarded-for is the client's (the host's proxy adds it); only for the rate limit, hashed
    const ip = (await headers()).get('x-forwarded-for')?.split(',')[0]?.trim() || null;
    const r = await requestLocalCode(id.value, ip);
    if (r === 'rate') redirect('/login?error=rate');
    if (r === 'unavailable') redirect('/login?error=unavailable');
    (await cookies()).set(LOGIN_EMAIL_COOKIE, id.value, cookieOptions(15 * 60));
    redirect('/login?step=code');
  }
  const email = raw.trim().toLowerCase();
  if (!EMAIL_RE.test(email)) redirect('/login?error=email');
  const r = await sendCode(config(), email);
  if (r.rateLimited) redirect('/login?error=rate');
  if (!r.ok) redirect('/login?error=unavailable');
  (await cookies()).set(LOGIN_EMAIL_COOKIE, email, cookieOptions(15 * 60));
  redirect('/login?step=code');
}

/** Step 2: code -> session. Only users with an active seller membership get in. */
async function verifyCodeAction_(formData: FormData) {
  const jar = await cookies();
  const email = jar.get(LOGIN_EMAIL_COOKIE)?.value;
  if (!email) redirect('/login?error=expired');
  const code = toLatinDigits(String(formData.get('code') ?? '').trim());
  if (!CODE_RE.test(code)) redirect('/login?step=code&error=code');

  if (authProvider() === 'local') {
    const s = await verifyLocalCode(email, code);
    if (s === 'no_store') { jar.delete(LOGIN_EMAIL_COOKIE); redirect('/login?error=membership'); }
    if (!s) redirect('/login?step=code&error=code');
    jar.set(SESSION_COOKIE, s.accessToken, cookieOptions(s.expiresIn));
    jar.set(REFRESH_COOKIE, s.refreshToken, cookieOptions(REFRESH_MAX_AGE_S));
    jar.delete(LOGIN_EMAIL_COOKIE);
    // a store that came from another store's page or invitation (0138); never blocks the login
    const ref = jar.get('bi_ref')?.value;
    if (s.newStore && ref && /^[sgipmf]:[0-9A-Za-z]{10}$/.test(ref)) {
      const claims = await verifySessionToken(s.accessToken);
      if (claims) {
        await withTenant(claims, (db) => db.query('SELECT public.record_store_referral($1, $2)', ref.split(':')))
          .catch((e) => console.error(`store referral not recorded: ${e?.message}`));
      }
      jar.delete('bi_ref');
    }
    redirect('/');
  }
  const cfg = config();
  const s = await verifyCode(cfg, email, code);
  if (!s.ok) redirect(`/login?step=code&error=${s.status === 429 ? 'rate' : 'code'}`);

  const claims = await verifySessionToken(s.accessToken);
  if (!claims) {
    // valid Supabase user, but the access token hook gave no seller: no active membership
    await logout(cfg, s.accessToken).catch(() => null);
    jar.delete(LOGIN_EMAIL_COOKIE);
    redirect('/login?error=membership');
  }
  jar.set(SESSION_COOKIE, s.accessToken, cookieOptions(s.expiresIn));
  jar.set(REFRESH_COOKIE, s.refreshToken, cookieOptions(REFRESH_MAX_AGE_S));
  jar.delete(LOGIN_EMAIL_COOKIE);
  redirect('/');
}

async function restartLoginAction_() {
  (await cookies()).delete(LOGIN_EMAIL_COOKIE);
  redirect('/login');
}

// ---- what the forms call: a failure becomes a notice on the same page, never the error screen (src/lib/flash.ts)
export async function requestCodeAction(formData: FormData) { return guarded(() => requestCodeAction_(formData)); }
export async function verifyCodeAction(formData: FormData) { return guarded(() => verifyCodeAction_(formData)); }
export async function restartLoginAction() { return guarded(() => restartLoginAction_()); }
export async function signupAction(formData: FormData) { return guarded(() => signupAction_(formData)); }
