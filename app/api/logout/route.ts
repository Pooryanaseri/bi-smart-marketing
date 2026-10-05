import { NextResponse, type NextRequest } from 'next/server';
import { REFRESH_COOKIE, SESSION_COOKIE } from '@/lib/auth';
import { authConfigFromEnv, logout } from '@/lib/gotrue.mjs';

// Ends the session on both sides: Supabase revokes the refresh token, and the
// browser drops both cookies. A failed revoke still signs the browser out.
export async function POST(req: NextRequest) {
  const cfg = authConfigFromEnv();
  const access = req.cookies.get(SESSION_COOKIE)?.value;
  if (cfg && access) await logout(cfg, access).catch(() => null);
  const res = NextResponse.redirect(new URL(cfg ? '/login' : '/', req.url), 303);
  res.cookies.delete(SESSION_COOKIE);
  res.cookies.delete(REFRESH_COOKIE);
  return res;
}
