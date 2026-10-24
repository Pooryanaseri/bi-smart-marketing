import type { MetadataRoute } from 'next';

/** Installable on the phone's home screen (Android, and iPhone via "Add to Home Screen"). */
export default function manifest(): MetadataRoute.Manifest {
  return {
    name: 'هوش تجاری فروشگاه',
    short_name: 'فروشگاه',
    description: 'ثبت فروش، تحلیل و پیشنهادهای سودآور برای فروشگاه شما',
    lang: 'fa',
    dir: 'rtl',
    start_url: '/today',
    scope: '/',
    display: 'standalone',
    background_color: '#f4f7f6',
    theme_color: '#0f766e',
    icons: [
      { src: '/icons/icon-192.png', sizes: '192x192', type: 'image/png' },
      { src: '/icons/icon-512.png', sizes: '512x512', type: 'image/png' },
      { src: '/icons/maskable-512.png', sizes: '512x512', type: 'image/png', purpose: 'maskable' },
    ],
    shortcuts: [
      { name: 'ثبت فروش', url: '/sell', icons: [{ src: '/icons/icon-192.png', sizes: '192x192' }] },
      { name: 'امروز چه کنم؟', url: '/today', icons: [{ src: '/icons/icon-192.png', sizes: '192x192' }] },
    ],
  };
}
