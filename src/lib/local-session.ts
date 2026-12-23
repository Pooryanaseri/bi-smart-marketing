import {activationCredential,isActivationCredential} from './activation.mjs';
import 'server-only';
import { withPublicActions } from './db';
import { hashPassword, verifyPassword } from './password-auth.mjs';
import { accessTokenFor, emailKey, ipKey, newRefreshToken, REFRESH_DAYS, tokenHash } from './local-auth.mjs';

export interface LocalSession { accessToken: string; refreshToken: string; expiresIn: number; newStore?: boolean }

function sessionFrom(r: {ok?: boolean; user_id?: string; claims?: Record<string,unknown>; family?: string}, refresh: string): LocalSession | null {
  if (!r?.ok || !r.family || !r.user_id || !r.claims) return null;
  const access = accessTokenFor(r.user_id, {...r.claims, session_family:r.family});
  return access ? {accessToken:access,refreshToken:refresh,expiresIn:3600} : null;
}

async function lookup(email: string, ip: string | null) {
  return withPublicActions(async db => (await db.query('SELECT public.local_password_lookup($1,$2,$3) AS r',[email,emailKey(email),ipKey(ip)])).rows[0].r);
}
export async function startPasswordLogin(email: string, password: string, ip: string | null) {
  if(isActivationCredential(password)) return {kind:'invalid'} as const;
  const entry = await lookup(email,ip);
  if (entry.rate) return {kind:'rate'} as const;
  if (!await verifyPassword(password,entry.verifier) || !entry.user_id) return {kind:'invalid'} as const;
  const refresh = newRefreshToken();
  const r = await withPublicActions(async db => (await db.query('SELECT public.local_password_start($1,$2,$3,NULL,NULL,NULL,NULL) AS r',[entry.user_id,entry.verifier,tokenHash(refresh)])).rows[0].r);
  if (r.change) return {kind:'change'} as const;
  const session = sessionFrom(r,refresh);
  return session ? {kind:'session',session} as const : {kind:'invalid'} as const;
}

export async function changeLocalPassword(email: string, current: string, next: string, ip: string | null) {
  if(isActivationCredential(current)||isActivationCredential(next)) return 'invalid';
  const entry=await lookup(email,ip);
  if (entry.rate) return 'rate';
  if (!await verifyPassword(current,entry.verifier) || !entry.user_id) return 'invalid';
  const verifier=await hashPassword(next);
  const ok=await withPublicActions(async db=>(await db.query('SELECT public.local_password_change($1,$2,$3) AS ok',[entry.user_id,entry.verifier,verifier])).rows[0].ok);
  return ok?'ok':'invalid';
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

/** Signup creates a new isolated owner identity. It never recovers an existing account. */
export async function registerPasswordOwner(phone: string | null,email: string | null,store: string,industry: string,password: string,ip: string | null) {
  if (isActivationCredential(password)||!signupEnabled()) return 'invalid';
  const ident=phone??email!;
  const entry=await lookup(ident,ip);
  if (entry.rate) return 'rate';
  const verifier=await hashPassword(password);
  return withPublicActions(async db=>(await db.query('SELECT public.local_password_signup($1,$2,$3,$4,$5,$6,$7) AS r',[phone,email,store,industry,verifier,emailKey(ident),ipKey(ip)])).rows[0].r);
}
export const signupEnabled = () => process.env.AUTH_PROVIDER === 'local' && process.env.SIGNUP_ENABLED === 'true';

// A single compare-and-swap consumes the invitation. Do not query or disclose role before verification.
export async function activateLocalAccount(id:string,token:string,password:string,ip:string|null){
  const credential=activationCredential(token);
  if(!credential||isActivationCredential(password)||token===password)return 'invalid';
  const entry=await lookup(id,ip);
  if(entry.rate)return 'rate';
  if(!await verifyPassword(credential,entry.verifier)||!entry.user_id)return 'invalid';
  const next=await hashPassword(password);
  const refresh=newRefreshToken();
  return withPublicActions(async db=>{
    if(!activationCredential(token))return 'invalid' as const;
    const updated=await db.query('SELECT public.local_password_change($1,$2,$3) AS ok',[entry.user_id,entry.verifier,next]);
    if(!updated.rows[0]?.ok)return 'invalid' as const;
    const r=await db.query('SELECT public.local_password_start($1,$2,$3,NULL,NULL,NULL,NULL) AS r',[entry.user_id,next,tokenHash(refresh)]);
    return sessionFrom(r.rows[0].r,refresh)??'ready' as const;
  });
}
