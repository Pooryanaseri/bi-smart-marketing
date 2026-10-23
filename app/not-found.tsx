import Link from 'next/link';

/** A link to something that does not exist, or belongs to another store (RLS hides it the same way). */
export default function NotFound() {
  return (
    <main className="shell">
      <div className="card status-card">
        <div className="card-body">
          <h1>این صفحه پیدا نشد</h1>
          <p>نشانی اشتباه است، یا آنچه دنبالش هستید حذف شده یا در فروشگاه شما نیست.</p>
          <div className="actions-row"><Link href="/" className="btn btn-primary">داشبورد</Link><Link href="/today" className="btn">امروز چه کنم؟</Link></div>
        </div>
      </div>
    </main>
  );
}
