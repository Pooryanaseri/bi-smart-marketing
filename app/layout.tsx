import type { Metadata, Viewport } from 'next';
import { getSessionClaims } from '@/lib/auth';
import { withTenant } from '@/lib/db';
import { AppShell } from './app-shell';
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
  const f = await frame();
  return (
    <html lang="fa" dir="rtl">
      <head>
        <link rel="preconnect" href="https://fonts.googleapis.com" />
        <link rel="preconnect" href="https://fonts.gstatic.com" crossOrigin="" />
        {/* Root layout wraps every route, so this is not a single-page font. */}
        {/* eslint-disable-next-line @next/next/no-page-custom-font */}
        <link
          rel="stylesheet"
          href="https://fonts.googleapis.com/css2?family=Vazirmatn:wght@400;500;600;700;800&display=swap"
        />
      </head>
      <body>{f ? <AppShell storeName={f.storeName} isOwner={f.isOwner}>{children}</AppShell> : children}</body>
    </html>
  );
}
