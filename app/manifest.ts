import type { MetadataRoute } from 'next';
import { BRAND } from '@/lib/brand.mjs';

/** Installable on the phone's home screen (Android, and iPhone via "Add to Home Screen"). */
export default function manifest(): MetadataRoute.Manifest {
  return {
    name: `${BRAND.name}: ${BRAND.tagline}`,
    short_name: BRAND.name,
    description: `${BRAND.tagline}. ثبت فروش، شناخت مشتری و پیشنهادهای سودآور.`,
    lang: 'fa',
    dir: 'rtl',
    start_url: '/',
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
      { name: 'امروز', url: '/', icons: [{ src: '/icons/icon-192.png', sizes: '192x192' }] },
    ],
  };
}
