import { NextResponse, type NextRequest } from 'next/server';
import { countsAsClick, LINK_CODE } from '@/lib/click.mjs';
import { withPublicActions } from '@/lib/db';

// A message's short link (migration 0095): records the customer's click once and sends them to the store's chosen
// page. Previews and scanners are redirected without being counted. Nothing about the customer is passed on.
async function handle(req: NextRequest, code: string) {
  const gone = () => new NextResponse('این پیوند دیگر فعال نیست.', { status: 404, headers: { 'content-type': 'text/plain; charset=utf-8' } });
  if (!LINK_CODE.test(code)) return gone();
  const counted = countsAsClick(req.method, req.headers.get('user-agent'));
  const url = await withPublicActions(async (db) =>
    (await db.query<{ u: string | null }>('SELECT public.record_click($1, now(), $2) AS u', [code, counted])).rows[0].u);
  if (!url) return gone();
  return NextResponse.redirect(url, { status: 302, headers: { 'cache-control': 'no-store', 'referrer-policy': 'no-referrer' } });
}

export async function GET(req: NextRequest, { params }: { params: Promise<{ code: string }> }) {
  return handle(req, (await params).code);
}

export async function HEAD(req: NextRequest, { params }: { params: Promise<{ code: string }> }) {
  return handle(req, (await params).code);
}
