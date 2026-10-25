'use client';
// Shown when a page fails to render (a database outage, a bug): the frame and menu stay, the owner gets
// a Persian explanation and a retry, not the framework's English error screen. Details stay in the server log.
import Link from 'next/link';

export default function PageError({ error, reset }: { error: Error & { digest?: string }; reset: () => void }) {
  return (
    <main className="shell">
      <div className="card status-card">
        <div className="card-body">
          <h1>این صفحه باز نشد</h1>
          <p>مشکلی پیش آمد و صفحه کامل ساخته نشد. داده‌های شما دست نخورده است. چند لحظه بعد دوباره تلاش کنید.</p>
          <div className="actions-row">
            <button type="button" className="btn btn-primary" onClick={reset}>تلاش دوباره</button>
            <Link href="/" className="btn">صفحه اصلی</Link>
          </div>
          {error.digest && <p className="muted">کد پیگیری برای پشتیبانی: <bdi dir="ltr">{error.digest}</bdi></p>}
        </div>
      </div>
    </main>
  );
}
