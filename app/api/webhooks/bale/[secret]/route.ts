import { timingSafeEqual } from 'node:crypto';
import { NextResponse, type NextRequest } from 'next/server';
import { baleEnabled, baleProvider, parseBaleUpdate } from '@/lib/bale.mjs';
import { withPublicActions } from '@/lib/db';
import { handleBaleSeller, type BaleMember } from '@/modules/bale-sales';

// The Bale bot's webhook (migration 0101). Register it with setWebhook at APP_BASE_URL/api/webhooks/bale/<BALE_WEBHOOK_SECRET>.
// /start <code> links the customer's chat to the store (their consent for Bale); «لغو» or /stop withdraws it everywhere.
// 0163: a member's own code links the member's chat; any other text from a linked member is a sale (modules/bale-sales).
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
  const bale = baleProvider({ token: process.env.BALE_BOT_TOKEN! });
  if (u.kind === 'text') {
    // only a linked member's chat is answered; a customer's message is left as before (nothing stored, no reply)
    const m = await withPublicActions(async (db) => (await db.query<BaleMember>('SELECT * FROM public.bale_member($1)', [u.chatId])).rows[0]);
    if (!m) return NextResponse.json({ ok: true });
    const r = await handleBaleSeller(m, u.chatId, u.messageId, u.text).catch((e: Error) => {
      console.error(`bale sale: ${e.message}`);
      return { text: 'مشکلی پیش آمد و چیزی ثبت نشد. چند دقیقه بعد دوباره بفرستید یا از اپ ثبت کنید.', replyMarkup: undefined };
    });
    await bale.send({ chatId: u.chatId, text: r.text, replyMarkup: r.replyMarkup });
    return NextResponse.json({ ok: true });
  }
  let reply: string;
  if (u.kind === 'start') {
    const r = await withPublicActions(async (db) => (await db.query<{ r: { status: string; store?: string } }>(
      'SELECT public.bale_link($1, $2) AS r', [u.code, u.chatId])).rows[0].r);
    reply = r.status === 'linked'
      ? `پیام‌های ${r.store} از این پس اینجا به شما می‌رسد. هر وقت نخواستید، «لغو» بفرستید.`
      : r.status === 'owner_linked'   // 0136: the owner's own chat, for the digest and the morning brief
        ? `اعلان‌ها و خلاصه صبح ${r.store} از این پس اینجا می‌رسد. برای قطع، «لغو» بفرستید.`
        : r.status === 'member_linked'   // 0163: a member's own chat, for recording sales
          ? `این گفت‌وگو به ${r.store} وصل شد. از این پس فروش را همین‌جا در یک جمله بنویسید؛ مثلاً «۲ شال نخی نقد». «راهنما» برای نمونه‌های بیشتر.`
          : 'این پیوند معتبر نیست. لطفاً پیوند تازه را از فروشگاه بگیرید.';
  } else {
    const n = await withPublicActions(async (db) => (await db.query<{ n: number }>('SELECT public.bale_unlink($1) AS n', [u.chatId])).rows[0].n);
    reply = n ? 'انجام شد. دیگر از اینجا پیامی برایتان فرستاده نمی‌شود.' : 'پیامی از اینجا برای شما فعال نبود.';
  }
  await bale.send({ chatId: u.chatId, text: reply });
  return NextResponse.json({ ok: true });
}
