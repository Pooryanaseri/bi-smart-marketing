import Link from 'next/link';
import { redirect } from 'next/navigation';
import { getSessionClaims } from '@/lib/auth';
import { withTenant } from '@/lib/db';
import { analyticsAsOf } from '@/lib/as-of';
import { toman } from '@/lib/explain.mjs';
import { faInt } from '@/lib/format';
import { MONTHS_FA } from '@/lib/goal.mjs';
import { getTourist } from '@/modules/tourist';
import { PrintButton } from '../accounting/invoices/[id]/print-button';
import { productNamesAction } from '../actions';

export const dynamic = 'force-dynamic';

const ar = new Intl.NumberFormat('ar-u-nu-arab', { maximumFractionDigits: 0 });
const en = new Intl.NumberFormat('en-US', { maximumFractionDigits: 0 });
const fa = new Intl.NumberFormat('fa-IR', { maximumFractionDigits: 0 });

/**
 * «فصل گردشگری» (0148): what tourists buy and buy together (by the customers classified as tourists, or by the season's
 * months when there are too few of them), price tags in Persian, Arabic and English to print, and the products' names
 * for the tags. No discount is suggested.
 */
export default async function TouristPage() {
  const claims = await getSessionClaims('/tourist');
  if (!claims) redirect('/');
  const asOf = analyticsAsOf();
  const t = await withTenant(claims, (db) => getTourist(db, asOf));
  const tags = t.favorites.slice(0, 12);
  return (
    <main className="shell">
      <header className="topbar no-print">
        <div>
          <h1>فصل گردشگری</h1>
          <div className="muted">
            {t.inSeason ? 'الان فصل گردشگری است.' : 'الان فصل گردشگری نیست؛ برای آماده شدن.'} فصل این فروشگاه: {t.months.map((m) => MONTHS_FA[m - 1]).join('، ')} و تعطیلات نوروز
            {' · '}<Link href="/settings">تغییر ماه‌ها</Link>
          </div>
        </div>
        <div className="topbar-actions"><PrintButton /></div>
      </header>

      <section aria-labelledby="fav-h" className="no-print" style={{ display: 'grid', gap: 12 }}>
        <div className="section-head"><h2 id="fav-h" style={{ margin: 0 }}>گردشگرها چه می‌خرند</h2></div>
        {t.favorites.length === 0 ? <p className="muted">هنوز داده کافی نیست.</p> : (
          <>
            <p className="muted" style={{ margin: 0 }}>{t.basis === 'tourist_customers'
              ? 'از خرید مشتری‌هایی که گردشگر تشخیص داده شده‌اند (۳۶۵ روز اخیر).'
              : 'هنوز مشتری گردشگر کافی شناخته نشده؛ این فهرست از فروش ماه‌های فصل گردشگری است، فقط کالاهایی که در فصل بیشتر از بقیه سال فروش رفته‌اند.'}</p>
            <ol className="goal-steps">
              {t.favorites.slice(0, 8).map((f) => (
                <li key={f.product_id}><strong>{f.name}</strong>
                  <span className="muted"> · {faInt(f.units)} فروش به {faInt(f.buyers)} خریدار{f.lift ? ` · ${fa.format(Math.round((f.lift - 1) * 100))}٪ بیشتر از بقیه سال` : ''}{f.on_hand != null ? ` · موجودی ${faInt(f.on_hand)}` : ''}</span></li>
              ))}
            </ol>
          </>
        )}
      </section>

      <details className="home-more"><summary>بسته سوغاتی</summary><section aria-labelledby="pair-h" className="no-print" style={{ display: 'grid', gap: 12, marginBlockStart: 16 }}>
        <div className="section-head"><h2 id="pair-h" style={{ margin: 0 }}>بسته سوغاتی: کنار هم بگذارید</h2></div>
        {t.pairs.length === 0 ? <p className="muted">هنوز دو کالایی که گردشگرها با هم بخرند پیدا نشده است.</p> : (
          <ol className="goal-steps">
            {t.pairs.slice(0, 5).map((p) => (
              <li key={`${p.a_id}-${p.b_id}`}><strong>{p.a_name} + {p.b_name}</strong>
                <span className="muted"> · {faInt(p.together)} بار با هم · با هم {toman(p.price)}، سود {toman(p.unit_profit)}</span></li>
            ))}
          </ol>
        )}
        <p className="muted" style={{ margin: 0 }}>بدون تخفیف؛ فقط کنار هم چیدن و پیشنهاد سر صندوق. اگر بسته تخفیف‌دار می‌خواهید، از «سبد و بسته» با سنجش سود بسازید.</p>
      </section></details>

      <section aria-labelledby="tags-h" style={{ marginBlockStart: 16 }}>
        <div className="section-head no-print"><h2 id="tags-h" style={{ margin: 0 }}>برچسب قیمت سه‌زبانه (برای چاپ)</h2></div>
        {tags.length === 0 ? <p className="muted no-print">کالایی برای برچسب نیست.</p> : (
          <div className="price-tags">
            {tags.map((f) => (
              <div key={f.product_id} className="price-tag">
                <div className="pt-fa">{f.name}</div>
                {f.name_ar && <div className="pt-ar" lang="ar">{f.name_ar}</div>}
                {f.name_en && <div className="pt-en" lang="en" dir="ltr">{f.name_en}</div>}
                <div className="pt-price">{fa.format(f.price)} تومان</div>
                <div className="pt-price-x"><span lang="ar">{ar.format(f.price)} تومان</span> · <span lang="en" dir="ltr">{en.format(f.price)} Toman</span></div>
              </div>
            ))}
          </div>
        )}
      </section>

      <details className="home-more"><summary>نام کالاها</summary><section aria-labelledby="names-h" className="no-print" style={{ display: 'grid', gap: 12, marginBlockStart: 16 }}>
        <div className="section-head"><h2 id="names-h" style={{ margin: 0 }}>نام کالا برای برچسب</h2></div>
        {tags.map((f) => (
          <form key={f.product_id} action={productNamesAction} className="card"><div className="card-body" style={{ display: 'grid', gap: 6 }}>
            <input type="hidden" name="productId" value={f.product_id} />
            <strong>{f.name}</strong>
            <label>عربی<input name="name_ar" defaultValue={f.name_ar ?? ''} maxLength={120} lang="ar" /></label>
            <label>انگلیسی<input name="name_en" defaultValue={f.name_en ?? ''} maxLength={120} lang="en" dir="ltr" /></label>
            <button type="submit" className="btn">ذخیره</button>
          </div></form>
        ))}
      </section></details>
    </main>
  );
}
