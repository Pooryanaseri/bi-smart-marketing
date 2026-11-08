import { createHash } from 'node:crypto';
import { NextResponse, type NextRequest } from 'next/server';
import { withPublicActions } from '@/lib/db';

// «چاپگر مجازی» (migration 0164): the shop computer's agent (public/kimia-printer-agent.mjs) sends one printed receipt.
// Auth: X-Kimia-Agent (the agent's id) + Authorization: Bearer <its token>; only the token's SHA-256 is compared, in
// the database. Off unless PRINTER_AGENT_ENABLED=true (kill switch). Nothing is recorded here: the receipt waits for a
// person in «ثبت فروش ← رسیدهای چاپگر».
const UUID_RE = /^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/i;
const HASH_RE = /^[0-9a-f]{64}$/;
const MAX_BYTES = 64 * 1024;

export async function POST(req: NextRequest) {
  if (process.env.PRINTER_AGENT_ENABLED !== 'true') return NextResponse.json({ error: 'printer agents are off' }, { status: 503 });
  const agent = req.headers.get('x-kimia-agent') ?? '';
  const token = (req.headers.get('authorization') ?? '').replace(/^Bearer\s+/i, '');
  if (!UUID_RE.test(agent) || token.length < 20 || token.length > 200) return NextResponse.json({ error: 'unauthorized' }, { status: 401 });
  const raw = await req.text();
  if (raw.length > MAX_BYTES) return NextResponse.json({ error: 'too large' }, { status: 413 });
  let b: { text?: unknown; image_only?: unknown; printed_at?: unknown; hash?: unknown };
  try { b = JSON.parse(raw); } catch { return NextResponse.json({ error: 'invalid json' }, { status: 422 }); }
  const text = typeof b.text === 'string' ? b.text : '';
  const printedAt = typeof b.printed_at === 'string' && !Number.isNaN(Date.parse(b.printed_at)) ? new Date(b.printed_at).toISOString() : null;
  const hash = typeof b.hash === 'string' && HASH_RE.test(b.hash) ? b.hash : null;
  if (!printedAt || !hash || text.length > 20000) return NextResponse.json({ error: 'invalid receipt' }, { status: 422 });
  const tokenHash = createHash('sha256').update(token).digest('hex');
  const r = await withPublicActions(async (db) => (await db.query<{ r: { status: string; id?: string } }>(
    'SELECT public.receive_printed_receipt($1, $2, $3, $4, $5, $6) AS r', [agent, tokenHash, text, b.image_only === true, printedAt, hash])).rows[0].r);
  const status = { stored: 200, duplicate: 200, refused: 401, invalid: 422, limit: 429 }[r.status] ?? 500;
  return NextResponse.json({ status: r.status }, { status });
}
