'use client';

import { useEffect } from 'react';

/** Registers the service worker (public/sw.js) in production only: in development it would hide fresh code. */
export function SwRegister() {
  useEffect(() => {
    if (process.env.NODE_ENV !== 'production' || !('serviceWorker' in navigator)) return;
    navigator.serviceWorker.register('/sw.js').catch(() => {});
  }, []);
  return null;
}
