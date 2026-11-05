'use client';

import { useEffect, useState } from 'react';

// the browser's install event (Chrome, Edge, Samsung Internet on Android and desktop); not in the DOM typings
interface InstallPrompt extends Event { prompt(): Promise<void>; userChoice: Promise<{ outcome: 'accepted' | 'dismissed' }> }
const KEY = 'install-hint-hidden';

/**
 * «نصب روی گوشی»: where the browser offers it (Android, desktop Chrome/Edge), one tap installs the app; on iPhone and
 * iPad Safari, which has no such button, the two taps that do it. Hidden once installed (opened as an app) or closed.
 */
export function InstallApp() {
  const [prompt, setPrompt] = useState<InstallPrompt | null>(null);
  const [ios, setIos] = useState(false);
  const [hidden, setHidden] = useState(true);       // shown only after the browser is known (no flash, same first render)
  useEffect(() => {
    const standalone = window.matchMedia('(display-mode: standalone)').matches || (navigator as Navigator & { standalone?: boolean }).standalone === true;
    let closed = false;
    try { closed = localStorage.getItem(KEY) === '1'; } catch { /* private mode: show it */ }
    if (standalone || closed) return;
    const ua = navigator.userAgent;
    const isIos = /iPhone|iPad|iPod/.test(ua) || (ua.includes('Macintosh') && navigator.maxTouchPoints > 1);
    setIos(isIos && /Safari/.test(ua) && !/CriOS|FxiOS|EdgiOS/.test(ua));
    setHidden(false);
    const onPrompt = (e: Event) => { e.preventDefault(); setPrompt(e as InstallPrompt); };
    const onInstalled = () => setHidden(true);
    window.addEventListener('beforeinstallprompt', onPrompt);
    window.addEventListener('appinstalled', onInstalled);
    return () => { window.removeEventListener('beforeinstallprompt', onPrompt); window.removeEventListener('appinstalled', onInstalled); };
  }, []);
  if (hidden || (!prompt && !ios)) return null;
  const close = () => { setHidden(true); try { localStorage.setItem(KEY, '1'); } catch { /* fine */ } };
  return (
    <div className="install-app" role="note">
      <span className="install-icon" aria-hidden>📲</span>
      <div style={{ flex: 1, minInlineSize: 0 }}>
        <strong>این اپ را روی گوشی نصب کنید</strong>
        <div className="muted">
          {prompt ? 'با یک لمس، مثل یک اپ روی صفحه اصلی گوشی؛ بدون فروشگاه اپ.'
            : <>در Safari دکمه اشتراک‌گذاری <span aria-hidden>⬆︎</span> را بزنید و بعد «Add to Home Screen» (افزودن به صفحه اصلی).</>}
        </div>
      </div>
      {prompt && (
        <button type="button" className="btn btn-primary" onClick={async () => { await prompt.prompt(); const c = await prompt.userChoice; if (c.outcome === 'accepted') setHidden(true); setPrompt(null); }}>
          نصب
        </button>
      )}
      <button type="button" className="btn install-close" onClick={close} aria-label="بستن">✕</button>
    </div>
  );
}
