import { NextResponse, type NextRequest } from 'next/server';
import { withPublicActions } from '@/lib/db';
import { deliveryId, shopWebhookSecret, verifyShopSignature } from '@/lib/shop-webhook.mjs';

// Orders pushed by the online shop (migrations 0055-0056). Three switches: the global
// SHOP_WEBHOOKS_ENABLED=true, a master key, and the connection turned on by the
// owner. The body is only queued here (after the signature check); the worker
// job:shop-events imports it with the seller's claims through import_batch.
// Unsigned traffic is kept off the database: size is checked before reading,
// connection lookups are cached (30 s, unknown/disabled ids 5 s), and each client address and
// each connection id has a request budget per minute.
const UUID = /^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/i;
const MAX_BYTES = 1_048_576;
const CACHE_MS = 30_000;
const MISS_CACHE_MS = 5_000;   // a connection just turned on is reachable within 5 s
const PER_IP_PER_MIN = 120;
const PER_ID_PER_MIN = 600;
const GENERIC_MAX_SKEW_MS = 15 * 60_000;

type Conn = { kind: string; secret_version: number } | null;
const cache = new Map<string, { at: number; conn: Conn }>();
const hits = new Map<string, { minute: number; n: number }>();

function overBudget(key: string, limit: number, now: number): boolean {
  const minute = Math.floor(now / 60_000);
  const h = hits.get(key);
  if (!h || h.minute !== minute) {
    if (hits.size > 10_000) hits.clear();
    hits.set(key, { minute, n: 1 });
    return false;
  }
  h.n += 1;
  return h.n > limit;
}

async function connection(id: string, now: number, fresh = false): Promise<Conn> {
  const c = cache.get(id);
  if (!fresh && c && now - c.at < (c.conn ? CACHE_MS : MISS_CACHE_MS)) return c.conn;
  const conn = await withPublicActions(async (db) =>
    ((await db.query('SELECT kind, secret_version FROM public.shop_integration_for_webhook($1)', [id])).rows[0] as Conn) ?? null);
  if (cache.size > 10_000) cache.clear();
  cache.set(id, { at: now, conn });
  return conn;
}

/** Reads at most MAX_BYTES; null when the body is larger. */
async function readCapped(req: NextRequest): Promise<string | null> {
  if (!req.body) return '';
  const reader = req.body.getReader();
  const chunks: Uint8Array[] = [];
  let size = 0;
  for (;;) {
    const { done, value } = await reader.read();
    if (done) break;
    size += value.byteLength;
    if (size > MAX_BYTES) { await reader.cancel().catch(() => {}); return null; }
    chunks.push(value);
  }
  return Buffer.concat(chunks).toString('utf8');
}

export async function POST(req: NextRequest, ctx: { params: Promise<{ id: string }> }) {
  const master = process.env.SHOP_WEBHOOK_MASTER_KEY;
  if (process.env.SHOP_WEBHOOKS_ENABLED !== 'true' || !master || master.length < 32) {
    return NextResponse.json({ error: 'shop webhooks are switched off' }, { status: 503 });
  }
  const { id } = await ctx.params;
  if (!UUID.test(id)) return NextResponse.json({ error: 'not found' }, { status: 404 });
  const now = Date.now();
  // the client can put anything first in x-forwarded-for; the platform's own value is x-real-ip or the last entry
  const ip = req.headers.get('x-real-ip')?.trim() || req.headers.get('x-forwarded-for')?.split(',').pop()?.trim() || 'unknown';
  if (overBudget(`ip:${ip}`, PER_IP_PER_MIN, now) || overBudget(`id:${id.toLowerCase()}`, PER_ID_PER_MIN, now)) {
    return NextResponse.json({ error: 'too many requests' }, { status: 429, headers: { 'retry-after': '60' } });
  }
  if (Number(req.headers.get('content-length') ?? 0) > MAX_BYTES) return NextResponse.json({ error: 'payload too large' }, { status: 413 });
  const raw = await readCapped(req);
  if (raw === null) return NextResponse.json({ error: 'payload too large' }, { status: 413 });

  let conn = await connection(id.toLowerCase(), now);
  // a disabled or unknown connection looks the same from outside
  if (!conn) return NextResponse.json({ error: 'not found' }, { status: 404 });

  // WooCommerce checks a new webhook URL with an unsigned form ping ("webhook_id=12")
  if (conn.kind === 'woocommerce' && /^webhook_id=\d+$/.test(raw.trim())) return NextResponse.json({ status: 'ping' });

  let signed = verifyShopSignature(conn.kind, raw, req.headers, shopWebhookSecret(master, id.toLowerCase(), conn.secret_version));
  // a key rotated since the lookup was cached: look again, at most once per 5 s per connection
  const cachedAt = cache.get(id.toLowerCase())?.at ?? now;
  if (!signed && now - cachedAt > MISS_CACHE_MS) {
    conn = await connection(id.toLowerCase(), now, true);
    if (!conn) return NextResponse.json({ error: 'not found' }, { status: 404 });
    signed = verifyShopSignature(conn.kind, raw, req.headers, shopWebhookSecret(master, id.toLowerCase(), conn.secret_version));
  }
  if (!signed) return NextResponse.json({ error: 'unauthorized' }, { status: 401 });
  let payload: unknown;
  try { payload = JSON.parse(raw); } catch { return NextResponse.json({ error: 'expected JSON' }, { status: 400 }); }
  if (!payload || typeof payload !== 'object') return NextResponse.json({ error: 'expected a JSON object' }, { status: 400 });
  if (conn.kind === 'generic') {
    // the signed body carries its own time, so an old captured body cannot be replayed later
    const sent = Date.parse(String((payload as { sent_at?: unknown }).sent_at ?? ''));
    if (Number.isNaN(sent) || Math.abs(now - sent) > GENERIC_MAX_SKEW_MS) {
      return NextResponse.json({ error: 'sent_at missing or more than 15 minutes off' }, { status: 400 });
    }
  }

  const status = await withPublicActions(async (db) =>
    (await db.query('SELECT public.receive_shop_event($1, $2, $3::jsonb, $4) AS s',
      [id.toLowerCase(), deliveryId(conn.kind, raw, req.headers), raw, conn.secret_version])).rows[0].s as string);
  if (status === 'disabled') { cache.delete(id.toLowerCase()); return NextResponse.json({ error: 'not found' }, { status: 404 }); }
  // signed with the previous key: refused at once by the database, whatever the cache says
  if (status === 'stale_key') { cache.delete(id.toLowerCase()); return NextResponse.json({ error: 'unauthorized' }, { status: 401 }); }
  if (status === 'too_large') return NextResponse.json({ error: 'payload too large' }, { status: 413 });
  return NextResponse.json({ status }, { status: status === 'queued' ? 202 : 200 });
}
