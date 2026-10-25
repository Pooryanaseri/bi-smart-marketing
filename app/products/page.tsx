import { randomUUID } from 'node:crypto';
import Link from 'next/link';
import { redirect } from 'next/navigation';
import { getSessionClaims } from '@/lib/auth';
import { withTenant } from '@/lib/db';
import { faDate, faInt } from '@/lib/format';
import { listCategories, listProducts, newArrivalsPreview, type ProductRow } from '@/modules/products';
import { REASON_LABEL } from '@/modules/action-engine';
import { newArrivalsAction, productSaveAction } from '../actions';

export const dynamic = 'force-dynamic';

/** The fields of a product form; the same for adding and editing. */
function Fields({ p, categories, adding }: { p?: ProductRow; categories: string; adding: boolean }) {
  return (
    <>
      <label>نام کالا<input name="name" defaultValue={p?.name ?? ''} required minLength={2} maxLength={120} /></label>
      <label>کد کالا (اختیاری؛ خالی = خودکار)<input name="sku" defaultValue={p?.sku ?? ''} maxLength={40} dir="ltr" /></label>
      <label>دسته (اختیاری)<input name="category" defaultValue={p?.category ?? ''} list={categories} maxLength={80} /></label>
      <label>قیمت فروش (تومان)<input name="sale_price" defaultValue={p?.sale_price ?? ''} inputMode="numeric" required dir="ltr" /></label>
      <label>قیمت خرید یا تمام‌شده (تومان){!adding && p && p.on_hand > 0 && <span className="muted"> — موجودی دارد؛ تغییرش از «خرید» در حسابداری</span>}
        <input name="cost_price" defaultValue={p?.cost_price ?? ''} inputMode="numeric" required={adding} readOnly={!adding && !!p && p.on_hand > 0} dir="ltr" />
      </label>
      {adding && <label>موجودی الان (اختیاری)<input name="stock" inputMode="numeric" dir="ltr" /></label>}
      <label>نقطه سفارش (اختیاری: با این موجودی هشدار خرید بده)<input name="reorder_point" defaultValue={p?.reorder_point ?? ''} inputMode="numeric" dir="ltr" /></label>
      <label>موجودی هدف (اختیاری)<input name="target_stock" defaultValue={p?.target_stock ?? ''} inputMode="numeric" dir="ltr" /></label>
      {!adding && <label className="sell-check"><input type="checkbox" name="is_active" defaultChecked={p?.is_active ?? true} /> <span>فعال (در فروش و تحلیل‌ها)</span></label>}
    </>
  );
}

/** Products (0123): the list with stock and recent sales; the owner adds and edits. Staff see it without costs. */
export default async function ProductsPage({ searchParams }: { searchParams: Promise<{ q?: string; all?: string; saved?: string; arrivals?: string; why?: string }> }) {
  const claims = await getSessionClaims();
  if (!claims) redirect('/');
  const owner = claims.seller_role === 'owner';
  const sp = await searchParams;
  const q = sp.q?.trim().slice(0, 80) || null;
  const all = sp.all === '1';
  const { rows, categories, arrivals, store } = await withTenant(claims, async (db) => ({
    rows: await listProducts(db, q, all), categories: await listCategories(db), arrivals: await newArrivalsPreview(db),
    store: (await db.query('SELECT name FROM public.sellers LIMIT 1')).rows[0]?.name as string,
  }));
  // what is in stock is what can be bought: those are ticked and named in the text (up to 3)
  const picked = arrivals.products.filter((p) => p.on_hand > 0).slice(0, 3);
  const low = rows.filter((p) => p.is_active && p.reorder_point != null && p.on_hand <= p.reorder_point).length;
  const noCost = owner ? rows.filter((p) => p.is_active && !(Number(p.cost_price) > 0)).length : 0;

  return (
    <main className="shell">
      <header className="topbar">
        <div><h1>کالاها</h1><div className="muted">{faInt(rows.length)} کالا{q ? ` برای «${q}»` : ''}{low ? ` · ${faInt(low)} کالا به نقطه سفارش رسیده` : ''}</div></div>
        <div className="topbar-actions"><Link href="/accounting?tab=purchase" className="btn">ثبت خرید (جنس رسیده)</Link><Link href="/import" className="btn">ورود از فایل</Link></div>
      </header>

      {sp.saved && <p className="notice" role="status">کالا ذخیره شد.</p>}
      {noCost > 0 && <p className="notice danger-notice">{faInt(noCost)} کالای فعال قیمت خرید ندارد؛ بدون آن سود و هیچ پیشنهاد تخفیفی حساب نمی‌شود.</p>}

      {sp.arrivals === 'pending' && (
        <p className="notice" role="status">پیام کالاهای تازه آماده شد و منتظر تأیید مالک است. {owner ? <Link href="/today">تأیید و ارسال در «امروز چه کنم؟»</Link> : 'مالک فروشگاه در «امروز چه کنم؟» آن را می‌بیند.'}</p>
      )}
      {sp.arrivals === 'refused' && <p className="notice danger-notice" role="alert">پیام آماده نشد: {REASON_LABEL[sp.why ?? ''] ?? 'متن یا مخاطبان مشکل دارند.'}</p>}

      {arrivals.products.length > 0 && (
        <details className="card" style={{ marginBlockEnd: 16 }} open={sp.arrivals ? true : undefined}>
          <summary className="card-body"><strong>خبر کالاهای تازه به مشتریان ویژه (VIP)</strong>
            <span className="muted"> · {faInt(arrivals.products.length)} کالای ۳۰ روز اخیر · {faInt(arrivals.vip_reachable)} مشتری ویژه با رضایت پیامک</span></summary>
          <form action={newArrivalsAction} className="card-body sell-form" style={{ paddingBlockStart: 0, maxInlineSize: 640 }}>
            <p className="muted" style={{ margin: 0 }}>
              مشتریان ویژه پیش از دیگران از کالاهای تازه خبردار می‌شوند. پیام فقط بعد از تأیید مالک فرستاده می‌شود؛ فقط به کسانی که رضایت پیامک داده‌اند؛
              با رعایت سقف پیام روزانه و ساعت سکوت؛ و ۲۰٪ مشتریان ویژه (گروه کنترل) پیام نمی‌گیرند تا اثر واقعی آن روی فروش سنجیده شود.
              ادعای «محدود» یا «فقط امروز» بدون مبنای واقعی پذیرفته نمی‌شود.
            </p>
            <fieldset style={{ border: 0, padding: 0, margin: 0, display: 'grid', gap: 6 }}>
              <legend>کدام کالاها؟ (حداکثر ۱۰)</legend>
              {arrivals.products.map((p) => (
                <label key={p.id} className="sell-check">
                  <input type="checkbox" name="productIds" value={p.id} defaultChecked={picked.some((x) => x.id === p.id)} />
                  <span>{p.name} <span className="muted">· موجودی {faInt(p.on_hand)} · {faDate(p.created_at)}</span></span>
                </label>
              ))}
            </fieldset>
            <label>متن پیام (قابل ویرایش)
              <textarea name="message" rows={4} maxLength={600} required
                defaultValue={`مشتری ویژه گرامی، کالاهای تازه ${store} رسید: ${(picked.length ? picked : arrivals.products.slice(0, 1)).map((p) => p.name).join('، ')}. پیش از دیگران به شما خبر می‌دهیم.`} />
              <span className="muted">اگر کالاها را عوض کردید، نامشان را در متن هم درست کنید.</span>
            </label>
            {arrivals.vip_reachable === 0 && <p className="notice" style={{ margin: 0 }}>هنوز مشتری ویژه‌ای با رضایت پیامک نیست؛ پیام آماده می‌شود ولی کسی آن را نمی‌گیرد.</p>}
            <button type="submit" className="btn btn-primary">آماده کردن پیام برای تأیید مالک</button>
          </form>
        </details>
      )}

      <datalist id="cats">{categories.map((c) => <option key={c} value={c} />)}</datalist>

      {owner && (
        <details className="card" open={rows.length === 0 && !q || undefined} style={{ marginBlockEnd: 16 }}>
          <summary className="card-body"><strong>+ کالای تازه</strong></summary>
          <form action={productSaveAction} className="card-body sell-form" style={{ paddingBlockStart: 0 }}>
            <input type="hidden" name="key" value={randomUUID()} />
            <Fields categories="cats" adding />
            <button type="submit" className="btn btn-primary">افزودن کالا</button>
          </form>
        </details>
      )}

      <form method="get" className="inline-form" style={{ marginBlockEnd: 12 }}>
        <input name="q" defaultValue={q ?? ''} placeholder="جست‌وجوی نام یا کد" aria-label="جست‌وجوی کالا" style={{ inlineSize: 240, flex: 'none' }} />
        <label className="sell-check"><input type="checkbox" name="all" value="1" defaultChecked={all} /> <span>غیرفعال‌ها هم</span></label>
        <button type="submit" className="btn">جست‌وجو</button>
      </form>

      {rows.length === 0 ? <p className="notice">{q ? 'کالایی پیدا نشد.' : 'هنوز کالایی تعریف نشده است.'}</p> : (
        <div className="card"><div className="table-wrap"><table>
          <thead><tr><th scope="col">کالا</th><th scope="col">موجودی</th><th scope="col">قیمت فروش</th><th scope="col">فروش ۳۰ روز</th>{owner && <th scope="col">قیمت خرید</th>}<th scope="col">آخرین فروش</th></tr></thead>
          <tbody>{rows.map((p) => {
            const lowStock = p.is_active && p.reorder_point != null && p.on_hand <= p.reorder_point;
            return (
              <tr key={p.id} className={p.is_active ? undefined : 'muted'}>
                <td className="wrap">
                  {owner ? (
                    <details open={sp.saved === p.id || undefined}>
                      <summary><strong>{p.name}</strong> <span className="muted" dir="ltr">{p.sku}</span>{p.category && <span className="muted"> · {p.category}</span>}{!p.is_active && <span className="badge neutral"> غیرفعال</span>}</summary>
                      <form action={productSaveAction} className="sell-form" style={{ marginBlockStart: 8 }}>
                        <input type="hidden" name="productId" value={p.id} />
                        {q && <input type="hidden" name="q" value={q} />}
                        <Fields p={p} categories="cats" adding={false} />
                        <button type="submit" className="btn btn-primary">ذخیره</button>
                      </form>
                    </details>
                  ) : <><strong>{p.name}</strong> <span className="muted" dir="ltr">{p.sku}</span></>}
                </td>
                <td>{faInt(p.on_hand)}{lowStock && <span className="badge warning"> کم</span>}</td>
                <td>{faInt(p.sale_price)}</td>
                <td>{faInt(p.sold_30d)}</td>
                {owner && <td>{Number(p.cost_price) > 0 ? faInt(p.cost_price) : <span className="badge warning">ندارد</span>}</td>}
                <td>{p.last_sold_at ? faDate(p.last_sold_at) : '—'}</td>
              </tr>
            );
          })}</tbody>
        </table></div></div>
      )}
      <p className="muted">جنسی که رسید: «ثبت خرید» در حسابداری؛ موجودی و قیمت خرید (میانگین) خودکار به‌روز می‌شود. تغییر قیمت فروش در سابقه ممیزی می‌ماند.</p>
    </main>
  );
}
