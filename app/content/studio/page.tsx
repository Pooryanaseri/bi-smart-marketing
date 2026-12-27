import { signals } from '@/modules/hub/signals';
import { experiments } from '@/modules/hub/experiment';
import { getSessionClaims } from '@/lib/auth';
import { withTenant } from '@/lib/db';
import { analyticsAsOf, businessToday } from '@/lib/as-of';
import { getStorefront } from '@/modules/storefront';
import { destinations } from '@/lib/studio-channels.mjs';
import { redirect } from 'next/navigation';
import type { Product } from '@/modules/studio/copy';
import Studio from './studio';
export const dynamic = 'force-dynamic';
export default async function Page({
  searchParams,
}: {
  searchParams: Promise<{ product?: string; page?: string; revision?: string }>;
}) {
  const c = await getSessionClaims('/content/studio');
  if (c?.seller_role !== 'owner') redirect('/');
  const day = analyticsAsOf(),
    { product, page, revision } = await searchParams;
  const info = await withTenant(c, async (db) => {
    const store = (await db.query('SELECT name FROM public.sellers LIMIT 1')).rows[0].name;
    const products = (
      await db.query<Product>(
        `WITH sales AS (
 SELECT it.product_id,count(distinct i.id)::int sold FROM public.invoice_items it JOIN public.v_valid_invoices i
 ON i.seller_id=it.seller_id AND i.id=it.invoice_id WHERE i.status='completed' AND i.purchased_at>=app.day_start($1::date-29)
 AND i.purchased_at<app.day_start($1::date+1) GROUP BY it.product_id),
 stock AS (SELECT product_id,sum(quantity)::float8 AS qty FROM public.inventory_events GROUP BY product_id)
 SELECT p.id,p.name,coalesce(pc.name,'') category,coalesce(p.sale_price,0)::float8 price,stock.qty AS stock,coalesce(sales.sold,0) sold
 FROM public.products p LEFT JOIN public.product_categories pc ON pc.id=p.category_id
 LEFT JOIN stock ON stock.product_id=p.id LEFT JOIN sales ON sales.product_id=p.id
 WHERE p.is_active ORDER BY coalesce(stock.qty>0,false) DESC,6 DESC,p.name,p.id`,
        [day],
      )
    ).rows;
    const event =
      (
        await db.query(
          'SELECT title,event_date::text AS date FROM public.events_calendar WHERE event_date BETWEEN $1::date AND $1::date+7 ORDER BY event_date,title LIMIT 1',
          [day],
        )
      ).rows[0] ?? null;
    const shop = await getStorefront(db);
    const flags = (
      await db.query(
        "SELECT to_regclass('public.studio_queue') IS NOT NULL ready, EXISTS(SELECT FROM public.messaging_settings WHERE messaging_enabled) enabled",
      )
    ).rows[0];
    const history = flags.ready
      ? (
          await db.query(
            `SELECT id,caption,channel,state,destination,due::text,receipt FROM public.studio_queue ORDER BY (state='queued') DESC,due DESC LIMIT 100`,
          )
        ).rows
      : [];
    const audience =
      (
        await db.query(
          "select spec->>'audience' audience from public.acquisition_plans where closed is null and ends>=(now() at time zone app.business_tz())::date limit 1",
        )
      ).rows[0]?.audience ?? '';
    const winners = new Map((await experiments(db)).filter((t) => t.headline).map((t) => [t.id, t.headline]));
    const pages = (
      await db.query<{
        id: string;
        focus_product: string | null;
        brief: string | null;
        occasion: string | null;
        title: string;
        category: string;
        channel: string;
      }>(
        'select id,focus_product,brief,occasion,title,category,channel from public.hub_pages where active order by created_at desc',
      )
    ).rows.map((x) => ({
      ...x,
      brief:
        x.id === page && revision && ['compare', 'friction', 'attention', 'trust'].includes(revision)
          ? revision
          : x.brief,
      winner: winners.get(x.id) ?? null,
    }));
    return {
      signal: await signals(db),
      audience,
      pages,
      store,
      products,
      event,
      code: shop.enabled ? shop.code : null,
      history,
      enabled: flags.ready && flags.enabled && day === businessToday(),
    };
  });
  return (
    <Studio
      {...info}
      day={day}
      initialPage={page ?? ''}
      initial={info.pages.find((x) => x.id === page)?.focus_product ?? product ?? ''}
      targets={info.enabled ? destinations(c.seller_id) : {}}
    />
  );
}
