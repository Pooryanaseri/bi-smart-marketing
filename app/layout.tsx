import type { Metadata, Viewport } from 'next';
import { getSessionClaims } from '@/lib/auth';
import { withTenant } from '@/lib/db';
import { readFlash } from '@/lib/flash';
import { foldedPages } from '@/lib/business-profile.mjs';
import { AppShell } from './app-shell';
import { FlashNotice } from './flash-notice';
import './globals.css';

export const metadata: Metadata = {
  title: 'هوش تجاری فروشگاه',
  description: 'داشبورد هوش موجودی و سگمنت‌بندی مشتریان (RFM)',
};
export const viewport: Viewport = {
  themeColor: [{ media: '(prefers-color-scheme: light)', color: '#0f766e' }, { media: '(prefers-color-scheme: dark)', color: '#0b1220' }],
};

/** The store's name for the frame; a signed-out visitor (or a session without a store) gets the bare page. */
async function frame(): Promise<{ storeName: string; isOwner: boolean; folded: string[]; hasProfile: boolean } | null> {
  const claims = await getSessionClaims();
  if (!claims) return null;
  try {
    // the menu follows the kind of store (0093): pages it rarely needs fold into «پیشرفته»
    const r = await withTenant(claims, async (db) => (await db.query(`SELECT s.name, to_jsonb(p) AS profile
      FROM public.sellers s LEFT JOIN public.business_profiles p ON p.seller_id = s.id LIMIT 1`)).rows[0]);
    return r?.name ? {
      storeName: r.name, isOwner: claims.seller_role === 'owner',
      folded: foldedPages(r.profile).map((f) => f.href), hasProfile: r.profile != null,
    } : null;
  } catch {
    return null;                                             // the page itself reports a database problem
  }
}

export default async function RootLayout({ children }: { children: React.ReactNode }) {
  const [f, flash] = await Promise.all([frame(), readFlash()]);
  return (
    <html lang="fa" dir="rtl">
      <head>
        {/* self-hosted fonts (see globals.css): fetch the Persian files first so text does not reflow */}
        <link rel="preload" href="/fonts/vazirmatn-arabic-wght-normal.woff2" as="font" type="font/woff2" crossOrigin="" />
        <link rel="preload" href="/fonts/estedad-arabic-wght-normal.woff2" as="font" type="font/woff2" crossOrigin="" />
      </head>
      <body>
        {f
          ? <AppShell storeName={f.storeName} isOwner={f.isOwner} folded={f.folded} askProfile={f.isOwner && !f.hasProfile} notice={<FlashNotice flash={flash} />}>{children}</AppShell>
          : <><FlashNotice flash={flash} />{children}</>}
      </body>
    </html>
  );
}
