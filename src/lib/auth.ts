import { permitted } from './support-policy';
import { cache } from 'react';
import { redirect } from 'next/navigation';
import { withTenant, withPublicActions } from './db';
import 'server-only';
import { cookies } from 'next/headers';
import { authConfigFromEnv, jwks } from './gotrue.mjs';
import { authProvider, jwtSecretOf, LOCAL_ISSUER } from './local-auth.mjs';
import { DEMO_ISSUER, DEV_ISSUER, signHs256, verifyAccessToken } from './session-tokens.mjs';

export const SESSION_COOKIE = 'bi_session';
export const REFRESH_COOKIE = 'bi_refresh';
export const LOGIN_EMAIL_COOKIE = 'bi_login_email';
export const REFRESH_MAX_AGE_S = 7 * 24 * 3600;

export type SellerRole = 'owner' | 'staff' | 'support';
/** The owner, or the store's supporter (0183): may read the owner's analysis pages; only the owner decides. */
export const seesOwnerViews = (c: { seller_role?: SellerRole } | null | undefined) => c?.seller_role === 'owner' || c?.seller_role === 'support';

/** The owner, or a supporter (0186) — may prepare (products, imports, costs, wording…); the database decides finally
 *  (app.can_prepare: a supporter only with the owner's permission, from «همراه» up). Decisions stay owner-only. */
export const canPrepare = (c: { seller_role?: SellerRole } | null | undefined) => c?.seller_role === 'owner' || c?.seller_role === 'support';

/** Claims we rely on. seller_id is set by the auth server, never by the client. */
export interface TenantClaims {
  sub: string;
  role: 'authenticated';
  seller_id: string;
  kimia_team?: true;
  session_family?: string;
  /** Human role inside the seller. Only 'owner' may approve campaigns (GR-07). 'support' (0183): the app's supporter,
   *  staff rights plus reading the owner's analysis; decides nothing. */
  seller_role?: SellerRole;
  exp: number;
  iat: number;
}

const devLoginAllowed = () => process.env.NODE_ENV !== 'production' && process.env.DEV_LOGIN_ENABLED === 'true';
/**
 * The demo login (0156) is on while the operator sets DEMO_ACCESS_CODE (6+ characters) and a JWT_SECRET: one tap into a
 * sample store for presenting the app, in production too. Clearing the variable ends every demo session at once.
 * DEMO_LOGIN=open: the same without a code (anyone with the address enters the sample store, never a real one).
 */
export const demoOpen = () => (process.env.DEMO_LOGIN ?? '').trim().toLowerCase() === 'open';
export const demoLoginEnabled = () => (demoOpen() || (process.env.DEMO_ACCESS_CODE ?? '').trim().length >= 6) && jwtSecretOf().length >= 32;

export const cookieOptions = (maxAge: number) => ({
  httpOnly: true, sameSite: 'lax' as const, secure: process.env.NODE_ENV === 'production', path: '/', maxAge,
});

/** HS256 token of the demo login (0156): its own issuer, accepted only while the demo login is on. */
export function signDemoJwt(claims: { sub: string; seller_id: string; seller_role?: SellerRole }): string {
  return signHs256({ ...claims, role: 'authenticated', aud: 'authenticated', iss: DEMO_ISSUER }, jwtSecretOf());
}

/** HS256 token for the dev-login stand-in. Marked with its own issuer, refused in production. */
export function signDevJwt(claims: { sub: string; seller_id: string; seller_role?: SellerRole }): string {
  return signHs256({ ...claims, role: 'authenticated', aud: 'authenticated', iss: DEV_ISSUER }, jwtSecretOf());
}

/**
 * Verifies an access token: Supabase signing keys (JWKS) when SUPABASE_URL is
 * set, the legacy shared secret (JWT_SECRET) otherwise or in addition.
 */
export async function verifySessionToken(token: string): Promise<TenantClaims | null> {
  // the local login (0115) signs with JWT_SECRET and its own issuer: nothing else is accepted then
  if (authProvider() === 'local') {
    const claims = verifyAccessToken(token, { jwtSecret: jwtSecretOf(), issuer: LOCAL_ISSUER, allowDevIssuer: devLoginAllowed(), allowDemoIssuer: demoLoginEnabled() }) as TenantClaims | null;
    if (!claims) return null;
    // The issuer is read only after the signature has been verified. Legacy local OTP tokens are invalid after cutover.
    const issuer = JSON.parse(Buffer.from(token.split('.')[1], 'base64url').toString('utf8')).iss;
    if (issuer !== LOCAL_ISSUER) return claims;
    if (!claims.session_family) return null;
    const live = await withPublicActions(async db => (await db.query('SELECT public.local_password_session_live($1,$2) AS ok', [claims.sub, claims.session_family])).rows[0].ok).catch(() => false);
    return live ? claims : null;
  }
  const cfg = authConfigFromEnv();
  let kid: string | undefined;
  try {
    kid = JSON.parse(Buffer.from(token.split('.')[0], 'base64url').toString('utf8')).kid;
  } catch {
    return null;
  }
  const keys = cfg && kid ? await jwks(cfg, { forKid: kid }).catch(() => []) : [];
  return verifyAccessToken(token, {
    jwtSecret: jwtSecretOf(),
    jwks: keys,
    issuer: cfg?.issuer,
    allowDevIssuer: devLoginAllowed(),
    allowDemoIssuer: demoLoginEnabled(),
  }) as TenantClaims | null;
}

// Resolve the live membership on each request. A change does not wait for JWT renewal.
export async function liveAccess(claims: TenantClaims) {
  return withTenant(claims, async db => {
    const { rows } = await db.query(
      `SELECT role, to_jsonb(m)->'support_blocks' AS blocks, role = 'staff' AND coalesce((to_jsonb(m)->>'pos_only')::boolean,false) AS restricted FROM public.seller_members m
       WHERE seller_id = $1 AND user_id = $2 AND status = 'active'`, [claims.seller_id, claims.sub]);
    const m = rows[0];
    const blocked: string[] = m?.role === 'support' ? m.blocks ?? [] : [];
    return { restricted:m?.restricted !== false, blocked, role:m?.role as SellerRole | undefined };
  });
}

export async function registerOnly(claims:TenantClaims) { return (await liveAccess(claims)).restricted; }

// Only the register and the root layout may read a restricted session directly.
export const registerSession = cache(async () => {
  const token = (await cookies()).get(SESSION_COOKIE)?.value;
  const claims = token ? await verifySessionToken(token) : null;
  if (!claims) return {claims:null, restricted:false, blocked:[] as string[]};
  if (claims.kimia_team) return {claims, restricted:false, blocked:[] as string[]};
  const {restricted,blocked,role}=await liveAccess(claims);
  if (!role) return {claims:null, restricted:false, blocked:[] as string[]};
  return {claims:{...claims,seller_role:role},restricted,blocked};
});

export async function getSessionClaims(path = "unclassified"): Promise<TenantClaims | null> {
  const { claims, restricted,blocked } = await registerSession();
  if (claims?.kimia_team && !['/kimia-team','/oversight','/admin','/admin/pilot'].includes(path)) redirect('/kimia-team');
  if (restricted) redirect('/pos');
  if (claims?.seller_role==='staff' && !claims.kimia_team &&
      !['/','/sell','/customers','/inquiries','/pos','/care','/guide'].includes(path)) redirect('/sell');
  if (!permitted(blocked,path)) redirect('/support?denied=1');
  return claims;
}

export async function saleClaims(): Promise<TenantClaims | null> {
  const { claims, restricted } = await registerSession();
  if (claims?.kimia_team) return null;
  if (claims?.seller_role === 'support') return getSessionClaims('/sell');
  if (!claims || !restricted) return claims;
  const token = (await cookies()).get('kimia_pos')?.value;
  if (!token || !/^[a-f0-9-]{36}$/i.test(token)) return null;
  const active = await withTenant(claims, async db =>
    (await db.query('SELECT public.pos_station($1) AS station', [token])).rows[0]?.station);
  return active ? claims : null;
}
