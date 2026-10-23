'use client';
// The last resort when even the frame cannot render: plain HTML, inline styles, no dependency on the layout.
export default function GlobalError({ error, reset }: { error: Error & { digest?: string }; reset: () => void }) {
  return (
    <html lang="fa" dir="rtl">
      <body style={{ fontFamily: 'Vazirmatn, Tahoma, sans-serif', background: '#f2f6f5', color: '#0f1f1c', margin: 0, padding: 24 }}>
        <main style={{ maxWidth: 520, margin: '64px auto', background: '#fff', border: '1px solid #e2e9e7', borderRadius: 18, padding: 24 }}>
          <h1 style={{ fontSize: 22, marginTop: 0 }}>سامانه موقتاً در دسترس نیست</h1>
          <p>داده‌های شما دست نخورده است. چند لحظه بعد دوباره تلاش کنید.</p>
          <button type="button" onClick={reset}
            style={{ font: 'inherit', padding: '8px 16px', borderRadius: 12, border: 0, background: '#0f766e', color: '#fff', cursor: 'pointer' }}>
            تلاش دوباره
          </button>
          {error.digest && <p style={{ color: '#4a5c58', fontSize: 13 }}>کد پیگیری: <bdi dir="ltr">{error.digest}</bdi></p>}
        </main>
      </body>
    </html>
  );
}
