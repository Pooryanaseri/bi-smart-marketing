import { timingSafeEqual } from 'node:crypto';
import { NextResponse, type NextRequest } from 'next/server';
import { baleEnabled, baleProvider, parseBaleUpdate } from '@/lib/bale.mjs';
import { withPublicActions } from '@/lib/db';

// The Bale bot's webhook (migration 0101). Register it with setWebhook at APP_BASE_URL/api/webhooks/bale/<BALE_WEBHOOK_SECRET>.
// /start <code> links the customer's chat to the store (their consent for Bale); «لغو» or /stop withdraws it everywhere.
// Off unless BALE_ENABLED=true. Always answers 200 for an authentic call so Bale does not retry a handled update.
function authorized(secret: string): boolean {
  const expected = process.env.BALE_WEBHOOK_SECRET;
  if (!expected || expected.length < 32) return false;
  const a = Buffer.from(secret), b = Buffer.from(expected);
  return a.length === b.length && timingSafeEqual(a, b);
}

export async function POST(req: NextRequest, { params }: { params: Promise<{ secret: string }> }) {
  if (!baleEnabled()) return NextResponse.json({ error: 'bale disabled' }, { status: 503 });
  if (!authorized((await params).secret)) return NextResponse.json({ error: 'unauthorized' }, { status: 401 });
  const u = parseBaleUpdate(await req.json().catch(() => null));
  if (u.kind === 'ignore') return NextResponse.json({ ok: true });
  let reply: string;
  if (u.kind === 'start') {
    const r = await withPublicActions(async (db) => (await db.query<{ r: { status: string; store?: string } }>(
      'SELECT public.bale_link($1, $2) AS r', [u.code, u.chatId])).rows[0].r);
    reply = r.status === 'linked'
      ? `پیام‌های ${r.store} از این پس اینجا به شما می‌رسد. هر وقت نخواستید، «لغو» بفرستید.`
      : r.status === 'owner_linked'   // 0136: the owner's own chat, for the digest and the morning brief
        ? `اعلان‌ها و خلاصه صبح ${r.store} از این پس اینجا می‌رسد. برای قطع، «لغو» بفرستید.`
        : 'این پیوند معتبر نیست. لطفاً پیوند تازه را از فروشگاه بگیرید.';
  } else {
    const n = await withPublicActions(async (db) => (await db.query<{ n: number }>('SELECT public.bale_unlink($1) AS n', [u.chatId])).rows[0].n);
    reply = n ? 'انجام شد. دیگر از اینجا پیامی برایتان فرستاده نمی‌شود.' : 'پیامی از اینجا برای شما فعال نبود.';
  }
  await baleProvider({ token: process.env.BALE_BOT_TOKEN! }).send({ chatId: u.chatId, text: reply });
  return NextResponse.json({ ok: true });
}
