import { randomUUID } from 'node:crypto';
import Link from 'next/link';
import { redirect } from 'next/navigation';
import { getSessionClaims } from '@/lib/auth';
import { withTenant } from '@/lib/db';
import { faInt } from '@/lib/format';
import { listSellProducts, listTillAddons, tillAddonResults } from '@/modules/quick-sale';
import { toman } from '@/lib/explain.mjs';
import { quickProductAction } from '../actions';
import { QuickSaleForm } from './form';

export const dynamic = 'force-dynamic';

/** A sale from the phone (0117), for stores that sell in the shop or on Instagram without shop software. */
export default async function SellPage({ searchParams }: { searchParams: Promise<{ ok?: string; t?: string; new?: string; product?: string; consent?: string; inv?: string; vip?: string }> }) {
  const claims = await getSessionClaims();
  if (!claims) redirect('/');
  const owner = claims.seller_role === 'owner';
  const q = await searchParams;
  const { products, addons, results } = await withTenant(claims, async (db) => ({
    products: await listSellProducts(db), addons: await listTillAddons(db), results: await tillAddonResults(db),
  }));
  const ok = q.ok && /^[A-Z]-\d{6}$/.test(q.ok) ? q.ok : null;

  return (
    <main className="shell sell">
      <header className="topbar">
        <div><h1>ثبت فروش</h1><div className="muted">هر فروش، حضوری یا اینستاگرامی، در چند ثانیه؛ همان فاکتور حسابداری و موجودی</div></div>
        <div className="topbar-actions"><Link href="/accounting?tab=sale" className="btn">فاکتور کامل</Link></div>
      </header>

      {ok && (
        <p className="notice" role="status">
          فروش {ok} ثبت شد{q.t && /^\d+$/.test(q.t) ? `: ${faInt(Number(q.t))} تومان` : ''}.{q.new === '1' ? ' مشتری تازه هم ثبت شد.' : ''}
          {q.vip && /^\d+$/.test(q.vip) ? ` تخفیف مشتریان ویژه (تأییدشده مالک): ${faInt(Number(q.vip))} تومان خودکار کم شد.` : ''}
          {q.inv && /^[0-9a-f-]{36}$/.test(q.inv) && <> <Link href={`/accounting/invoices/${q.inv}`}>چاپ فاکتور</Link></>}
        </p>
      )}
      {ok && q.consent && /^[0-9a-f-]{36}$/.test(q.consent) && (
        <p className="notice" role="status">
          این مشتری قبلاً رضایت پیامکی نداده بود (یا لغو کرده بود). رضایت تازه را فقط مالک، با ذکر مدرک، در <Link href={`/customers/${q.consent}`}>صفحه مشتری</Link> ثبت می‌کند.
        </p>
      )}

      {products.length === 0 ? (
        <p className="notice">هنوز کالایی تعریف نشده است. {owner ? 'اولین کالا را از پایین اضافه کنید، یا فهرست را از ' : 'از مالک بخواهید کالاها را اضافه کند ('}<Link href="/import">ورود داده</Link>{owner ? ' وارد کنید.' : ').'}</p>
      ) : (
        <QuickSaleForm key={ok ?? 'new'} products={products} addons={addons} preselect={q.product} defaultChannel="offline" />
      )}

      {results.shown > 0 && (
        <p className="muted" style={{ marginBlock: 12 }}>
          سؤال طلایی صندوق، ۳۰ روز اخیر: {faInt(results.shown)} بار پیشنهاد شد و {faInt(results.accepted)} بار مشتری برداشت
          {results.accepted > 0 ? `؛ سود خالص این اقلام ${toman(results.net_profit)}` : ''}.
        </p>
      )}

      {owner && (
        <details className="card sell-new" open={products.length === 0 || undefined}>
          <summary className="card-body"><strong>کالای تازه</strong></summary>
          <form action={quickProductAction} className="card-body sell-form" style={{ paddingBlockStart: 0 }}>
            <input type="hidden" name="key" value={randomUUID()} />
            <label>نام کالا<input name="name" required minLength={2} maxLength={120} /></label>
            <label>قیمت فروش (تومان)<input name="sale_price" inputMode="numeric" required dir="ltr" /></label>
            <label>قیمت خرید یا تمام‌شده (تومان)<input name="cost_price" inputMode="numeric" required dir="ltr" /></label>
            <label>موجودی الان (اختیاری)<input name="stock" inputMode="numeric" dir="ltr" /></label>
            <p className="muted" style={{ margin: 0 }}>قیمت خرید برای حساب سود واقعی لازم است؛ بدون آن هیچ پیشنهاد تخفیفی ساخته نمی‌شود.</p>
            <button type="submit" className="btn btn-primary">افزودن کالا</button>
          </form>
        </details>
      )}
    </main>
  );
}
