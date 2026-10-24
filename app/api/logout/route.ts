import { NextResponse, type NextRequest } from 'next/server';
import { REFRESH_COOKIE, SESSION_COOKIE } from '@/lib/auth';
import { authConfigFromEnv, logout } from '@/lib/gotrue.mjs';
import { authProvider } from '@/lib/local-auth.mjs';
import { logoutLocal } from '@/lib/local-session';

// Ends the session on both sides: Supabase revokes the refresh token, and the
// browser drops both cookies. A failed revoke still signs the browser out.
export async function POST(req: NextRequest) {
  const local = authProvider() === 'local';
  const cfg = local ? null : authConfigFromEnv();
  const access = req.cookies.get(SESSION_COOKIE)?.value;
  const refreshToken = req.cookies.get(REFRESH_COOKIE)?.value;
  if (local && refreshToken) await logoutLocal(refreshToken).catch(() => null);
  if (cfg && access) await logout(cfg, access).catch(() => null);
  const res = NextResponse.redirect(new URL(cfg || local ? '/login' : '/', req.url), 303);
  res.cookies.delete(SESSION_COOKIE);
  res.cookies.delete(REFRESH_COOKIE);
  return res;
}
