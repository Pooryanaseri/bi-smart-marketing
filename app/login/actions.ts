'use server';

import { cookies, headers } from 'next/headers';
import { redirect } from 'next/navigation';
import { guarded } from '@/lib/flash';
import { withTenant } from '@/lib/db';
import { registerOnly, cookieOptions, LOGIN_EMAIL_COOKIE, REFRESH_COOKIE, REFRESH_MAX_AGE_S, SESSION_COOKIE, verifySessionToken } from '@/lib/auth';
import { authConfigFromEnv, logout, sendCode, verifyCode } from '@/lib/gotrue.mjs';
import { authProvider, loginIdentifier } from '@/lib/local-auth.mjs';
import { requestLocalCode, requestSignup, signupEnabled, setLocalPassword, startPasswordLogin, confirmPasswordLogin, logoutLocal, type LocalSession } from '@/lib/local-session';
import { validPassword } from '@/lib/password-auth.mjs';
import { FA_DIGITS, latinDigit } from '@/lib/digits.mjs';
import { starterProfile } from '@/lib/industry-kits.mjs';
import { applyBusinessProfile } from '@/modules/settings';

const INDUSTRY_COOKIE = 'bi_industry';
const MFA_COOKIE = 'bi_password_challenge';
const PENDING_DEVICE_COOKIE = 'bi_pending_device';
const DEVICE_COOKIE = 'bi_trusted_device';
const isOpaque = (v: string | undefined): v is string => Boolean(v && /^[A-Za-z0-9_-]{43}$/.test(v));
const clientIP = async () => (await headers()).get('x-forwarded-for')?.split(',')[0]?.trim() || null;

const CODE_RE = /^\d{6,10}$/;
const toLatinDigits = (s: string) => s.replace(FA_DIGITS, latinDigit);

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
  const industry = String(formData.get('industry') ?? '');
  if (!starterProfile(industry)) redirect('/signup?error=industry');
  if (formData.get('terms') !== 'yes') redirect('/signup?error=terms');
  const ip = (await headers()).get('x-forwarded-for')?.split(',')[0]?.trim() || null;
  const { r, to } = await requestSignup(phone?.value ?? null, email?.value ?? null, store, ip);
  if (r === 'rate') redirect('/signup?error=rate');
  if (r === 'unavailable') redirect('/signup?error=unavailable');
  const jar = await cookies();
  jar.set(LOGIN_EMAIL_COOKIE, to, cookieOptions(15 * 60));
  jar.set(INDUSTRY_COOKIE, industry, cookieOptions(15 * 60));   // applied once the code makes the store (verifyCodeAction_)
  redirect('/login?step=code');
}

/** Step 1: email or mobile (local login, 0120) -> one-time code. The same answer for known and unknown ones. */
async function requestCodeAction_(formData: FormData) {
  const raw = String(formData.get('email') ?? '');
  if (authProvider() === 'local') {
    const id = loginIdentifier(raw);
    if (!id) redirect('/login?step=setup&error=identifier');
    // the first address in x-forwarded-for is the client's (the host's proxy adds it); only for the rate limit, hashed
    const ip = (await headers()).get('x-forwarded-for')?.split(',')[0]?.trim() || null;
    const r = await requestLocalCode(id.value, ip);
    if (r === 'rate') redirect('/login?step=setup&error=rate');
    if (r === 'unavailable') redirect('/login?step=setup&error=unavailable');
    (await cookies()).set(LOGIN_EMAIL_COOKIE, id.value, cookieOptions(15 * 60));
    redirect('/login?step=code');
  }
  const id = loginIdentifier(raw);
  if (!id) redirect('/login?error=identifier');
  const email = id.value;
  const r = await sendCode(config(), email);
  if (r.rateLimited) redirect('/login?error=rate');
  if (!r.ok) redirect('/login?error=unavailable');
  (await cookies()).set(LOGIN_EMAIL_COOKIE, email, cookieOptions(15 * 60));
  redirect('/login?step=code');
}

async function teamLanding(claims: NonNullable<Awaited<ReturnType<typeof verifySessionToken>>>) {
  if (!claims.kimia_team && claims.seller_role !== 'support') return;
  await withTenant(claims, async db => {
    if ((await db.query("SELECT to_regprocedure('public.kimia_team_login()') IS NOT NULL AS ready")).rows[0].ready)
      await db.query('SELECT public.kimia_team_login()');
  }).catch(() => console.error('team login timestamp unavailable'));
  if (claims.kimia_team) {
    const canMonitor=await withTenant(claims,async db=>(await db.query("SELECT public.support_role_live() IN ('admin','lead') AS allowed")).rows[0]?.allowed===true).catch(()=>false);
    redirect(canMonitor?'/oversight':'/kimia-team');
  }
  if (claims.seller_role === 'support') redirect('/support');
}

/** Step 2: code -> session with a live store or platform identity. */
async function verifyCodeAction_(formData: FormData) {
  const jar = await cookies();
  const email = jar.get(LOGIN_EMAIL_COOKIE)?.value;
  if (!email) redirect('/login?error=expired');
  const code = toLatinDigits(String(formData.get('code') ?? '').trim());
  if (!CODE_RE.test(code)) redirect('/login?step=code&error=code');

  if (authProvider() === 'local') {
    const password = String(formData.get('password') ?? '');
    if (!validPassword(password) || password !== String(formData.get('confirm_password') ?? '')) redirect('/login?step=code&error=password_length');
    const result = await setLocalPassword(email,code,password,await clientIP());
    if (result === 'rate') redirect('/login?step=code&error=rate');
    if (result !== 'ok') redirect('/login?step=code&error=code');
    const previous = jar.get(REFRESH_COOKIE)?.value;
    if (previous) await logoutLocal(previous).catch(() => null);
    jar.delete(SESSION_COOKIE); jar.delete(REFRESH_COOKIE); jar.delete(LOGIN_EMAIL_COOKIE);
    jar.delete(DEVICE_COOKIE); jar.delete(MFA_COOKIE); jar.delete(PENDING_DEVICE_COOKIE);
    redirect('/login?step=ready');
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
  await teamLanding(claims);
  redirect(await registerOnly(claims) ? '/pos' : '/');
}

/** All local password flows share the same session and role routing. */
async function completePasswordLogin(s: LocalSession) {
  const jar = await cookies();
  const claims = await verifySessionToken(s.accessToken);
  if (!claims) { await logoutLocal(s.refreshToken); redirect('/login?error=membership'); }
  const old = jar.get(REFRESH_COOKIE)?.value;
  if (old) await logoutLocal(old).catch(() => null);
  jar.set(SESSION_COOKIE,s.accessToken,cookieOptions(s.expiresIn));
  jar.set(REFRESH_COOKIE,s.refreshToken,cookieOptions(REFRESH_MAX_AGE_S));
  jar.delete(LOGIN_EMAIL_COOKIE); jar.delete(MFA_COOKIE); jar.delete(PENDING_DEVICE_COOKIE);
  const starter = starterProfile(jar.get(INDUSTRY_COOKIE)?.value ?? '');
  jar.delete(INDUSTRY_COOKIE);
  await teamLanding(claims);
  if (await registerOnly(claims)) redirect('/pos');
  if (claims.seller_role === 'owner') {
    await withTenant(claims, async db => {
      // Apply signup or operator-selected industry only if the store has not yet been initialized.
      const row = (await db.query(`SELECT s.industry FROM public.sellers s WHERE s.id = app.current_seller_id()
        AND NOT EXISTS (SELECT 1 FROM public.business_profiles b WHERE b.seller_id = s.id)`)).rows[0];
      if (row) { const profile = starter ?? (row.industry ? starterProfile(row.industry) : null); if (profile) await applyBusinessProfile(db,profile,true); }
    }).catch(() => console.error('business profile not applied at first login'));
  }
  redirect('/');
}
async function passwordLoginAction_(formData: FormData) {
  if (authProvider() !== 'local') redirect('/login');
  const id = loginIdentifier(String(formData.get('email') ?? ''));
  const password = String(formData.get('password') ?? '');
  if (!id) redirect('/login?error=identifier');
  if (!password || Buffer.byteLength(password,'utf8') > 512) redirect('/login?error=credentials');
  const jar = await cookies();
  jar.delete(MFA_COOKIE); jar.delete(PENDING_DEVICE_COOKIE); jar.delete(LOGIN_EMAIL_COOKIE);
  const device = jar.get(DEVICE_COOKIE)?.value;
  const remember = formData.get('remember') === 'yes';
  if (!remember) jar.delete(DEVICE_COOKIE);
  const result = await startPasswordLogin(id.value,password,await clientIP(),remember && isOpaque(device) ? device : null,remember);
  if (result.kind === 'rate') redirect('/login?error=rate');
  if (result.kind === 'unavailable') redirect('/login?error=unavailable');
  if (result.kind === 'invalid') redirect('/login?error=credentials');
  if (result.kind === 'mfa') {
    jar.set(MFA_COOKIE,result.challenge,cookieOptions(600));
    if (result.pendingDevice) jar.set(PENDING_DEVICE_COOKIE,result.pendingDevice,cookieOptions(600));
    redirect('/login?step=mfa');
  }
  if (result.kind === 'session') await completePasswordLogin(result.session);
}
async function confirmPasswordAction_(formData: FormData) {
  if (authProvider() !== 'local') redirect('/login');
  const jar = await cookies();
  const challenge = jar.get(MFA_COOKIE)?.value;
  if (!isOpaque(challenge)) redirect('/login?error=expired');
  const code = toLatinDigits(String(formData.get('code') ?? '').trim());
  if (!/^\d{6}$/.test(code)) redirect('/login?step=mfa&error=code');
  const result = await confirmPasswordLogin(challenge,code);
  if (!result) redirect('/login?step=mfa&error=code');
  const pending = jar.get(PENDING_DEVICE_COOKIE)?.value;
  if (result.remember && isOpaque(pending)) jar.set(DEVICE_COOKIE,pending,cookieOptions(30*24*3600));
  await completePasswordLogin(result.session);
}
export async function passwordLoginAction(formData: FormData) { return guarded(() => passwordLoginAction_(formData)); }
export async function confirmPasswordAction(formData: FormData) { return guarded(() => confirmPasswordAction_(formData)); }

async function restartLoginAction_() {
  const jar = await cookies();
  jar.delete(LOGIN_EMAIL_COOKIE); jar.delete(MFA_COOKIE); jar.delete(PENDING_DEVICE_COOKIE);
  redirect('/login');
}

// ---- what the forms call: a failure becomes a notice on the same page, never the error screen (src/lib/flash.ts)
export async function requestCodeAction(formData: FormData) { return guarded(() => requestCodeAction_(formData)); }
export async function verifyCodeAction(formData: FormData) { return guarded(() => verifyCodeAction_(formData)); }
export async function restartLoginAction() { return guarded(() => restartLoginAction_()); }
export async function signupAction(formData: FormData) { return guarded(() => signupAction_(formData)); }
