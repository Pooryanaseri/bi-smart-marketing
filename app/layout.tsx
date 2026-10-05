import type { Metadata } from 'next';
import './globals.css';

export const metadata: Metadata = {
  title: 'هوش تجاری فروشگاه',
  description: 'داشبورد هوش موجودی و سگمنت‌بندی مشتریان (RFM)',
};

export default function RootLayout({ children }: { children: React.ReactNode }) {
  return (
    <html lang="fa" dir="rtl">
      <head>
        <link rel="preconnect" href="https://fonts.googleapis.com" />
        <link rel="preconnect" href="https://fonts.gstatic.com" crossOrigin="" />
        {/* Root layout wraps every route, so this is not a single-page font. */}
        {/* eslint-disable-next-line @next/next/no-page-custom-font */}
        <link
          rel="stylesheet"
          href="https://fonts.googleapis.com/css2?family=Vazirmatn:wght@400;600;800&display=swap"
        />
      </head>
      <body>{children}</body>
    </html>
  );
}
