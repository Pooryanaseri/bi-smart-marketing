import { createHash, timingSafeEqual } from 'node:crypto';
import { NextResponse, type NextRequest } from 'next/server';
import { cookieOptions, demoLoginEnabled, demoOpen, SESSION_COOKIE, signDemoJwt } from '@/lib/auth';
import { withPublicActions } from '@/lib/db';
import { DEV_ACCOUNTS } from '@/lib/dev-accounts';
import { normalizeCode } from '@/lib/demo-code.mjs';
import { dbErrorKind } from '@/lib/db-errors.mjs';

// «ورود نمایشی» (0156): for presenting the app. On only while the operator sets DEMO_ACCESS_CODE; the visitor types
// that code and picks a sample user; the claims come from the database (public.demo_login_claims), which gives them
// only for a member of a sample store (sellers.is_demo). A real store can never be entered this way.
const DEMO_USERS = ['negarin-owner', 'negarin-staff'] as const;
const tries = new Map<string, { n: number; since: number }>();
const WINDOW_MS = 10 * 60_000, MAX_TRIES = 10;

const digest = (s: string) => createHash('sha256').update(s).digest();
const sameCode = (a: string, b: string) => timingSafeEqual(digest(a), digest(b));

export async function POST(req: NextRequest) {
  if (!demoLoginEnabled()) return NextResponse.json({ error: 'not found' }, { status: 404 });
  const back = (state: string) => NextResponse.redirect(new URL(`/?demo=${state}`, req.url), 303);

  // a guessed code: at most 10 tries per address in 10 minutes (per server instance)
  const ip = req.headers.get('x-forwarded-for')?.split(',')[0]?.trim() || 'unknown';
  const t = tries.get(ip);
  const now = Date.now();
  if (t && now - t.since < WINDOW_MS && t.n >= MAX_TRIES) return back('rate');

  const form = await req.formData();
  const code = normalizeCode(String(form.get('code') ?? ''));
  // DEMO_LOGIN=open: no code asked (a temporary presentation); otherwise the operator's code
  if (!demoOpen() && !sameCode(code, normalizeCode(process.env.DEMO_ACCESS_CODE ?? ''))) {
    tries.set(ip, t && now - t.since < WINDOW_MS ? { n: t.n + 1, since: t.since } : { n: 1, since: now });
    return back('code');
  }
  const account = String(form.get('account') ?? '');
  if (!(DEMO_USERS as readonly string[]).includes(account)) return back('code');
  const userId = DEV_ACCOUNTS[account as (typeof DEMO_USERS)[number]].userId;

  let claims: Record<string, unknown> | null;
  try {
    claims = await withPublicActions(async (db) =>
      (await db.query<{ c: Record<string, unknown> | null }>('SELECT public.demo_login_claims($1) AS c', [userId])).rows[0]?.c ?? null);
  } catch (e) {
    // no database connection for the app (RUNTIME_DATABASE_URL), or the schema is not there yet: say so on the page
    console.error(`demo login: ${(e as Error).message}`);
    const kind = dbErrorKind(e);
    return kind === 'schema' ? back('nodata') : NextResponse.redirect(new URL(`/?demo=db&why=${kind}`, req.url), 303);
  }
  if (!claims || typeof claims.seller_id !== 'string') return back('nodata');
  const role = claims.seller_role === 'owner' || claims.seller_role === 'staff' || claims.seller_role === 'support' ? claims.seller_role : undefined;
  const res = NextResponse.redirect(new URL('/', req.url), 303);
  res.cookies.set(SESSION_COOKIE, signDemoJwt({ sub: userId, seller_id: claims.seller_id, seller_role: role }), cookieOptions(8 * 3600));
  tries.delete(ip);
  return res;
}
