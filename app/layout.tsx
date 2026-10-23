import type { Metadata, Viewport } from 'next';
import { getSessionClaims } from '@/lib/auth';
import { withTenant } from '@/lib/db';
import { readFlash } from '@/lib/flash';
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
async function frame(): Promise<{ storeName: string; isOwner: boolean } | null> {
  const claims = await getSessionClaims();
  if (!claims) return null;
  try {
    const name = await withTenant(claims, async (db) => (await db.query<{ name: string }>('SELECT name FROM public.sellers LIMIT 1')).rows[0]?.name);
    return name ? { storeName: name, isOwner: claims.seller_role === 'owner' } : null;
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
          ? <AppShell storeName={f.storeName} isOwner={f.isOwner} notice={<FlashNotice flash={flash} />}>{children}</AppShell>
          : <><FlashNotice flash={flash} />{children}</>}
      </body>
    </html>
  );
}
