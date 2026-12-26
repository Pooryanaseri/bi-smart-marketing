'use server';
import { getSessionClaims } from '@/lib/auth';
import { withTenant } from '@/lib/db';
import { destinations } from '@/lib/studio-channels.mjs';
import { analyticsAsOf, businessToday } from '@/lib/as-of';
import { revalidatePath } from 'next/cache';
import sharp from 'sharp';
const path = '/content/studio';
const uuid = /^[a-f0-9]{8}(?:-[a-f0-9]{4}){3}-[a-f0-9]{12}$/i;
export async function cancel(id: string) {
  const c = await getSessionClaims(path);
  if (c?.seller_role !== 'owner' || !uuid.test(id)) return false;
  const n = await withTenant(
    c,
    async (db) =>
      (
        await db.query(
          "UPDATE public.studio_queue SET state='cancelled',picture=NULL WHERE id=$1 AND state='queued'",
          [id],
        )
      ).rowCount,
  );
  revalidatePath(path);
  return n === 1;
}
export async function approve(data: FormData) {
  const c = await getSessionClaims(path);
  if (c?.seller_role !== 'owner' || analyticsAsOf() !== businessToday()) return false;
  const value = (key: string) => String(data.get(key) ?? '');
  const channel = value('channel'),
    nonce = value('nonce'),
    id = value('id'),
    caption = value('caption').trim(),
    file = data.get('image'),
    due = value('due'),
    price = Number(value('price'));
  const target = destinations(c.seller_id);
  if (
    !Object.hasOwn(target, channel) ||
    target[channel as keyof typeof target] !== value('destination') ||
    !uuid.test(id) ||
    !uuid.test(nonce) ||
    !Number.isFinite(price) ||
    !caption ||
    caption.length > 1000 ||
    value('approved') !== 'yes' ||
    !(file instanceof File) ||
    file.size > 2200000
  )
    return false;
  const time = due ? Date.parse(due + '+03:30') : Date.now();
  if (!Number.isFinite(time) || time < Date.now() - 30000 || time > Date.now() + 31 * 86400000) return false;
  const input = sharp(Buffer.from(await file.arrayBuffer()), { limitInputPixels: 1080 * 1350 });
  const info = await input.metadata();
  if (
    info.format !== 'jpeg' ||
    info.width !== 1080 ||
    ![1080, 1350].includes(info.height) ||
    (info.orientation && info.orientation !== 1)
  )
    return false;
  const image = await input.jpeg({ quality: 95, chromaSubsampling: '4:4:4' }).toBuffer();
  if (image.length > 2200000) return false;
  const ok = await withTenant(c, async (db) => {
    const r = await db.query(
      `INSERT INTO public.studio_queue(product_id,product_name,price,channel,destination,caption,picture,nonce,due)
 SELECT p.id,p.name,p.sale_price,$4,$5,$6,$7,$8,$9 FROM public.products p
 WHERE p.id=$1 AND p.is_active AND p.name=$2 AND p.sale_price=$3
 AND EXISTS(SELECT FROM public.messaging_settings WHERE messaging_enabled)
 AND (SELECT sum(quantity) FROM public.inventory_events WHERE product_id=p.id AND seller_id=p.seller_id)>0
 ON CONFLICT(seller_id,nonce) DO NOTHING RETURNING id`,
      [id, value('name'), price, channel, value('destination'), caption, image, nonce, new Date(time)],
    );
    return r.rowCount === 1;
  });
  revalidatePath(path);
  return ok;
}
