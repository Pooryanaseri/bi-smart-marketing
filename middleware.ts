import { NextResponse, type NextRequest } from 'next/server';
import { authConfigFromEnv, refresh } from '@/lib/gotrue.mjs';

// Keeps a session alive (Supabase, or the local login of 0115 via /api/auth/refresh): when the access token is missing or about
// to expire and a refresh token exists, swap it for a new pair before the page
// renders. Nothing is verified here (the page verifies every token); a failed
// refresh clears both cookies, so a revoked session ends at once.
const SESSION_COOKIE = 'bi_session';
const REFRESH_COOKIE = 'bi_refresh';
const REFRESH_MAX_AGE_S = 7 * 24 * 3600;
const REFRESH_BEFORE_S = 60;

function expiresSoon(token: string | undefined): boolean {
  if (!token) return true;
  try {
    const b64 = token.split('.')[1].replace(/-/g, '+').replace(/_/g, '/');
    const exp = JSON.parse(atob(b64)).exp;
    return typeof exp !== 'number' || exp - Date.now() / 1000 < REFRESH_BEFORE_S;
  } catch {
    return true;
  }
}

type Refreshed = { ok: boolean; accessToken: string; refreshToken: string; expiresIn: number } | null;

// The middleware cannot reach the database, so the local login refreshes through its own route. Behind a proxy
// the public origin may not be reachable from inside the container: AUTH_INTERNAL_ORIGIN (e.g. http://127.0.0.1:3000).
async function refreshLocal(req: NextRequest, refreshToken: string): Promise<Refreshed> {
  const origin = process.env.AUTH_INTERNAL_ORIGIN || req.nextUrl.origin;
  const r = await fetch(`${origin}/api/auth/refresh`, {
    method: 'POST', headers: { 'content-type': 'application/json' }, body: JSON.stringify({ refresh_token: refreshToken }), cache: 'no-store',
  });
  if (r.status === 409) return null;   // a parallel request rotated it: leave the cookies alone
  if (!r.ok) return { ok: false, accessToken: '', refreshToken: '', expiresIn: 0 };
  const j = await r.json() as { access_token: string; refresh_token: string; expires_in: number };
  return { ok: true, accessToken: j.access_token, refreshToken: j.refresh_token, expiresIn: j.expires_in };
}

export async function middleware(req: NextRequest) {
  const local = process.env.AUTH_PROVIDER === 'local';
  const cfg = local ? null : authConfigFromEnv();
  const refreshToken = req.cookies.get(REFRESH_COOKIE)?.value;
  if ((!cfg && !local) || !refreshToken || !expiresSoon(req.cookies.get(SESSION_COOKIE)?.value)) return NextResponse.next();

  // a network error is not a rejection: keep the cookies and let the page ask for a login if the token is gone
  const s: Refreshed = local ? await refreshLocal(req, refreshToken).catch(() => null) : (await refresh(cfg!, refreshToken).catch(() => null)) as Refreshed;
  if (s === null && local) return NextResponse.next();
  const secure = process.env.NODE_ENV === 'production';
  if (!s?.ok) {
    req.cookies.delete(SESSION_COOKIE);
    req.cookies.delete(REFRESH_COOKIE);
    const res = NextResponse.next({ request: { headers: req.headers } });
    res.cookies.delete(SESSION_COOKIE);
    res.cookies.delete(REFRESH_COOKIE);
    return res;
  }
  // the page rendering this request must already see the new token
  req.cookies.set(SESSION_COOKIE, s.accessToken);
  req.cookies.set(REFRESH_COOKIE, s.refreshToken);
  const res = NextResponse.next({ request: { headers: req.headers } });
  const opts = { httpOnly: true, sameSite: 'lax' as const, secure, path: '/' };
  res.cookies.set(SESSION_COOKIE, s.accessToken, { ...opts, maxAge: s.expiresIn });
  res.cookies.set(REFRESH_COOKIE, s.refreshToken, { ...opts, maxAge: REFRESH_MAX_AGE_S });
  return res;
}

export const config = {
  // pages only: not static files or fonts, not the public opt-out link, not provider webhooks, not the refresh route
  matcher: ['/((?!_next/|api/webhooks/|api/auth/|u/|r/|f/|w/|fonts/|icons/|sw.js|offline.html|manifest.webmanifest|favicon.ico).*)'],
};
