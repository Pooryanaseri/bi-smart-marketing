import { withPublicActions } from '@/lib/db';
export const dynamic = 'force-dynamic';
export async function GET(_: Request, { params }: { params: Promise<{ key: string }> }) {
  const { key } = await params;
  if (!/^[a-f0-9]{8}-[a-f0-9]{4}-4[a-f0-9]{3}-[89ab][a-f0-9]{3}-[a-f0-9]{12}$/.test(key))
    return new Response(null, { status: 404 });
  const data = await withPublicActions(async (db) => {
    await db.query("SELECT set_config('app.studio_media',$1,true)", [key]);
    return (await db.query('SELECT picture FROM public.studio_queue LIMIT 1')).rows[0]?.picture;
  });
  return new Response(data ? new Uint8Array(data) : null, {
    status: data ? 200 : 404,
    headers: {
      'Cache-Control': 'private, no-store',
      'Content-Type': 'image/jpeg',
      'X-Content-Type-Options': 'nosniff',
      'X-Robots-Tag': 'noindex',
    },
  });
}
