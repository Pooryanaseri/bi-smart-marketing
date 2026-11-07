import Link from 'next/link';
import { signupEnabled } from '@/lib/local-session';
import { ScanForm } from './scan-form';
import { BRAND } from '@/lib/brand.mjs';

export const dynamic = 'force-dynamic';

/** «اسکن رایگان» (before signup): the store's own sales file, read in memory, answered with what it is losing. */
export default function ScanPage() {
  return (
    <main className="shell">
      <nav className="scan-top" aria-label="حساب">
        <span className="scan-brand"><span className="brand-mark" aria-hidden>{BRAND.mark}</span> {BRAND.name}</span>
        <span className="inline-form">
          <Link href="/" className="btn">ورود</Link>
          {signupEnabled() && <Link href="/signup" className="btn btn-primary">ساختن حساب</Link>}
        </span>
      </nav>
      <div className="card scan-page">
        <div className="card-body" style={{ display: 'grid', gap: 12 }}>
          <div>
            <h1 style={{ margin: 0, fontSize: 22 }}>اسکن رایگان فروش شما در ۵ دقیقه</h1>
            <p className="muted" style={{ margin: '6px 0 0' }}>
              گزارش فروش را از نرم‌افزار حسابداری (حسابفا، سپیدار، هلو، محک…) یا اکسل خودتان بگیرید و همین‌جا بدهید. ببینید کدام مشتریان همیشگی دارند می‌روند،
              کدام کالاها مانده‌اند و چه کالاهایی با هم فروش می‌روند. بدون ثبت‌نام.
            </p>
          </div>
          <ScanForm signup={signupEnabled()} />
        </div>
      </div>
    </main>
  );
}
