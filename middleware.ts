import { NextResponse, type NextRequest } from 'next/server';
import { authConfigFromEnv, refresh } from '@/lib/gotrue.mjs';

// Keeps a Supabase session alive: when the access token is missing or about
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

export async function middleware(req: NextRequest) {
  const cfg = authConfigFromEnv();
  const refreshToken = req.cookies.get(REFRESH_COOKIE)?.value;
  if (!cfg || !refreshToken || !expiresSoon(req.cookies.get(SESSION_COOKIE)?.value)) return NextResponse.next();

  const s = await refresh(cfg, refreshToken).catch(() => null);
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
  // pages only: not static files or fonts, not the public opt-out link, not provider webhooks
  matcher: ['/((?!_next/|api/webhooks/|u/|r/|f/|fonts/|favicon.ico).*)'],
};
