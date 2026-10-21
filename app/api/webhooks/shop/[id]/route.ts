import { NextResponse, type NextRequest } from 'next/server';
import { withPublicActions } from '@/lib/db';
import { deliveryId, shopWebhookSecret, verifyShopSignature } from '@/lib/shop-webhook.mjs';

// Orders pushed by the online shop (migration 0055). Three switches: the global
// SHOP_WEBHOOKS_ENABLED=true, a master key, and the connection turned on by the
// owner. The body is only queued here (after the signature check); the worker
// job:shop-events imports it with the seller's claims through import_batch.
const UUID = /^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/i;
const MAX_BYTES = 1_048_576;

export async function POST(req: NextRequest, ctx: { params: Promise<{ id: string }> }) {
  const master = process.env.SHOP_WEBHOOK_MASTER_KEY;
  if (process.env.SHOP_WEBHOOKS_ENABLED !== 'true' || !master || master.length < 32) {
    return NextResponse.json({ error: 'shop webhooks are switched off' }, { status: 503 });
  }
  const { id } = await ctx.params;
  if (!UUID.test(id)) return NextResponse.json({ error: 'not found' }, { status: 404 });
  const raw = await req.text();
  if (Buffer.byteLength(raw) > MAX_BYTES) return NextResponse.json({ error: 'payload too large' }, { status: 413 });

  const conn = await withPublicActions(async (db) =>
    (await db.query('SELECT kind, secret_version FROM public.shop_integration_for_webhook($1)', [id])).rows[0] as
      { kind: string; secret_version: number } | undefined);
  // a disabled or unknown connection looks the same from outside
  if (!conn) return NextResponse.json({ error: 'not found' }, { status: 404 });

  // WooCommerce checks a new webhook URL with an unsigned form ping ("webhook_id=12")
  if (conn.kind === 'woocommerce' && /^webhook_id=\d+$/.test(raw.trim())) return NextResponse.json({ status: 'ping' });

  if (!verifyShopSignature(conn.kind, raw, req.headers, shopWebhookSecret(master, id, conn.secret_version))) {
    return NextResponse.json({ error: 'unauthorized' }, { status: 401 });
  }
  let payload: unknown;
  try { payload = JSON.parse(raw); } catch { return NextResponse.json({ error: 'expected JSON' }, { status: 400 }); }
  if (!payload || typeof payload !== 'object') return NextResponse.json({ error: 'expected a JSON object' }, { status: 400 });

  const status = await withPublicActions(async (db) =>
    (await db.query('SELECT public.receive_shop_event($1, $2, $3::jsonb) AS s', [id, deliveryId(conn.kind, raw, req.headers), raw])).rows[0].s as string);
  if (status === 'disabled') return NextResponse.json({ error: 'not found' }, { status: 404 });
  if (status === 'too_large') return NextResponse.json({ error: 'payload too large' }, { status: 413 });
  return NextResponse.json({ status }, { status: status === 'queued' ? 202 : 200 });
}
