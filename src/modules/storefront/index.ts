import type { PoolClient } from 'pg';

/**
 * «ویترین آنلاین» (migration 0153): the public product page's switch, code and Bale username, and how many of the
 * inquiries came from it (30 days) and how many of those bought (the inquiry's own conversion, 0087).
 */
export interface Storefront { enabled: boolean; code: string | null; bale: string | null; requests30: number; converted30: number }

export async function getStorefront(db: PoolClient): Promise<Storefront> {
  const s = (await db.query('SELECT enabled, code, bale_username FROM public.storefront_settings')).rows[0];
  const r = (await db.query(`SELECT count(*)::int AS n, count(*) FILTER (WHERE i.status = 'converted')::int AS c
      FROM public.storefront_requests sr JOIN public.inquiries i ON i.id = sr.inquiry_id WHERE sr.created_at > now() - interval '30 days'`)).rows[0];
  return { enabled: Boolean(s?.enabled), code: s?.code ?? null, bale: s?.bale_username ?? null, requests30: r.n, converted30: r.c };
}

/** Owner only (the function refuses anyone else); returns the page's code. */
export async function setStorefront(db: PoolClient, enabled: boolean, bale: string) {
  return (await db.query('SELECT public.set_storefront($1, $2) AS c', [enabled, bale])).rows[0].c as string;
}
