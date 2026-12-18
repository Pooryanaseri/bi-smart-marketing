import 'server-only';
import { withPublicActions } from './db';
import { hashPassword, verifyPassword } from './password-auth.mjs';
import { accessTokenFor, codeHmac, emailKey, ipKey, newCode, newRefreshToken, REFRESH_DAYS, sendLoginCode, tokenHash } from './local-auth.mjs';

/**
 * The local login's database side (migration 0115): every call runs as app_public_actions, which may execute
 * exactly the four login functions; codes and tokens reach the database only as HMAC / sha256.
 */
export type CodeResult = 'sent' | 'rate' | 'unavailable';

/** Step 1 (an email or a +98 number, normalized). Unknown or disabled ones get 'sent' too: the page never tells whether an account exists. */
export async function requestLocalCode(email: string, ip: string | null): Promise<CodeResult> {
  const code = newCode();
  const status: string = await withPublicActions(async (db) => (await db.query(
    'SELECT public.local_password_request($1, $2, $3, $4) AS s', [emailKey(email), email, codeHmac(email, code), ipKey(ip)])).rows[0].s);
  if (status === 'rate') return 'rate';
  if (status !== 'send') return 'sent';
  const r = await sendLoginCode(email, code);
  if (!r.ok) console.error(`login email failed: ${r.error}`);
  return r.ok ? 'sent' : 'unavailable';
}

export interface LocalSession { accessToken: string; refreshToken: string; expiresIn: number; newStore?: boolean }

/** Initial setup and recovery: verify the OTP, set the password, revoke old sessions. Never signs in directly. */
export async function setLocalPassword(email: string, code: string, password: string, ip: string | null) {
  const allowed = await withPublicActions(async db => (await db.query('SELECT public.local_password_lookup($1,$2,$3) AS r', [email,emailKey(email),ipKey(ip)])).rows[0].r);
  if (allowed.rate) return 'rate';
  const verifier = await hashPassword(password);
  const r = await withPublicActions(async db => (await db.query('SELECT public.local_password_set($1,$2,$3,$4) AS r', [email,codeHmac(email,code),verifier,tokenHash(newRefreshToken())])).rows[0].r);
  return r?.ok ? 'ok' : 'invalid';
}

function sessionFrom(r: {ok?: boolean; user_id?: string; claims?: Record<string,unknown>; family?: string}, refresh: string): LocalSession | null {
  if (!r?.ok || !r.family || !r.user_id || !r.claims) return null;
  const access = accessTokenFor(r.user_id, {...r.claims, session_family:r.family});
  return access ? {accessToken:access,refreshToken:refresh,expiresIn:3600} : null;
}

export async function startPasswordLogin(email: string, password: string, ip: string | null, device: string | null, remember: boolean) {
  const entry = await withPublicActions(async db => (await db.query('SELECT public.local_password_lookup($1,$2,$3) AS r',[email,emailKey(email),ipKey(ip)])).rows[0].r);
  if (entry.rate) return {kind:'rate'} as const;
  if (!await verifyPassword(password,entry.verifier) || !entry.user_id) return {kind:'invalid'} as const;
  const refresh = newRefreshToken(), challenge = newRefreshToken(), code = newCode(), pendingDevice = remember ? newRefreshToken() : null;
  const r = await withPublicActions(async db => (await db.query('SELECT public.local_password_start($1,$2,$3,$4,$5,$6,$7) AS r', [entry.user_id,entry.verifier,tokenHash(refresh),tokenHash(challenge),codeHmac(challenge,code),device ? tokenHash(device) : null,pendingDevice ? tokenHash(pendingDevice) : null])).rows[0].r);
  if (r.rate) return {kind:'rate'} as const;
  if (r.mfa) {
    const sent = await sendLoginCode(r.destination,code);
    if (!sent.ok) return {kind:'unavailable'} as const;
    return {kind:'mfa',challenge,pendingDevice} as const;
  }
  const session = sessionFrom(r,refresh);
  return session ? {kind:'session',session} as const : {kind:'invalid'} as const;
}

export async function confirmPasswordLogin(challenge: string, code: string) {
  const refresh = newRefreshToken();
  const r = await withPublicActions(async db => (await db.query('SELECT public.local_password_confirm($1,$2,$3) AS r',[tokenHash(challenge),codeHmac(challenge,code),tokenHash(refresh)])).rows[0].r);
  const session = sessionFrom(r,refresh);
  return session ? {session,remember:r.remember === true} : null;
}

/** Rotates the refresh token; the membership is read again (a removed member is out). 'busy': a parallel request just did. */
export async function refreshLocal(oldToken: string): Promise<LocalSession | null | 'busy'> {
  const next = newRefreshToken();
  const r = await withPublicActions(async (db) => (await db.query(
    'SELECT public.local_auth_refresh($1, $2, $3) AS r', [tokenHash(oldToken), tokenHash(next), REFRESH_DAYS])).rows[0].r);
  if (r?.busy) return 'busy';
  const session = sessionFrom(r,next);
  if (!session && r?.ok) await logoutLocal(next);
  return session;
}

export async function logoutLocal(token: string): Promise<void> {
  await withPublicActions((db) => db.query('SELECT public.local_auth_logout($1)', [tokenHash(token)]));
}

/** Signup (0116, 0120): by phone and/or email; the code goes to the phone when there is one. Returns where it went. */
export async function requestSignup(phone: string | null, email: string | null, storeName: string, ip: string | null): Promise<{ r: CodeResult; to: string }> {
  const to = phone ?? email!;
  const code = newCode();
  const status: string = await withPublicActions(async (db) => (await db.query(
    'SELECT public.local_signup_request_v2($1, $2, $3, $4, $5, $6) AS s', [emailKey(to), phone, email, storeName, codeHmac(to, code), ipKey(ip)])).rows[0].s);
  if (status === 'rate') return { r: 'rate', to };
  if (status !== 'send') return { r: 'sent', to };
  const r = await sendLoginCode(to, code);
  if (!r.ok) console.error(`signup code failed: ${r.error}`);
  return { r: r.ok ? 'sent' : 'unavailable', to };
}

export const signupEnabled = () => process.env.AUTH_PROVIDER === 'local' && process.env.SIGNUP_ENABLED === 'true';
